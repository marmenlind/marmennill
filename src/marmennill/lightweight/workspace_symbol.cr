require "lsp/server"
require "uri"
require "compiler/crystal/syntax"
require "../utils"
require "../broken_source_fixer"
require "./index"

module Marmennill::Lightweight
  # Lists the symbols of an index matching a query: a case insensitive
  # substring match, symbols whose name starts with the query first.
  #
  # Only symbols defined in the project sources are listed: standard library
  # and dependency (`lib/`) symbols would otherwise drown the results.
  class WorkspaceSymbol
    def self.symbols(index : Index, root_path : String, query : String) : Array(LSP::SymbolInformation)
      new(index, root_path, query).symbols
    end

    def self.key(symbol : LSP::SymbolInformation)
      range = symbol.location.range
      {symbol.name, symbol.kind, symbol.container_name, symbol.location.uri,
       range.start.line, range.start.character, range.end.line, range.end.character}
    end

    # Cache only the symbol rows for sources outside the compiled graph.
    # Reconcile by content, including clients which never send file events.
    class Inventory
      @entries = {} of String => {String, Array(LSP::SymbolInformation)}
      @lock = Mutex.new

      def invalidate(path)
        @lock.synchronize { @entries.delete(path) }
      end

      def index(root, path, source, digest = Digest::SHA256.hexdigest(source))
        cached = @lock.synchronize { @entries[path]? }
        return cached[1] if cached && cached[0] == digest
        index = Index.from_source(source, path)
        unless index
          fixed = BrokenSourceFixer.fix(source)
          index = Index.from_source(fixed, path) if fixed != source
        end
        rows = if index
                 WorkspaceSymbol.new(index, root, "", {path => source}).symbols
               else
                 [] of LSP::SymbolInformation
               end
        @lock.synchronize { @entries[path] = {digest, rows} }
        rows
      end

      def symbols(project, snapshot, buffers, query)
        root = project.root_path
        needle = query.downcase
        files = project.workspace_source_paths.to_set
        buffers.each_key { |path| files << path if project.workspace_source?(path) }
        @lock.synchronize { @entries.reject! { |path, _| !files.includes?(path) } }
        compiled = {} of String => String
        results = [] of LSP::SymbolInformation
        files.each do |path|
          source = buffers[path]? || File.read(path)
          digest = Digest::SHA256.hexdigest(source)
          if snapshot && snapshot.includes?(path) && snapshot.generation.source_digest(path) == digest
            compiled[path] = source
          else
            index(root, path, source, digest).each do |row|
              results << row if row.name.downcase.includes?(needle)
            end
          end
        rescue File::Error
          invalidate(path)
        end
        if snapshot && !compiled.empty?
          results.concat(WorkspaceSymbol.new(snapshot.index, root, query, compiled).symbols)
        end
        results
      end
    end

    @lines = {} of String => Array(String)?

    def initialize(@index : Index, @root_path : String, @query : String, @sources : Hash(String, String)? = nil)
      # Anchored with a separator: `/proj-app` must not match the root `/proj`.
      @root_prefix = Utils.directory_prefix(root_path)
      @dependency_path = File.join(root_path, "lib", "")
      @needle = query.downcase
    end

    def symbols : Array(LSP::SymbolInformation)
      ranked = [] of {Int32, String, LSP::SymbolInformation}

      @index.types.each_value do |type_info|
        name = type_info.name.split("::").last
        if rank = rank(name)
          if symbol = type_symbol(type_info, name)
            ranked << {rank, name, symbol}
          end
        end

        type_info.methods.each do |method|
          next unless rank = rank(method.name)
          next unless symbol = method_symbol(type_info, method)

          ranked << {rank, method.name, symbol}
        end
      end

      @index.top_level_methods.each do |method|
        next unless rank = rank(method.name)
        next unless symbol = method_symbol(nil, method, owner_label: nil, kind: LSP::SymbolKind::Function)

        ranked << {rank, method.name, symbol}
      end

      ranked.sort_by! { |(rank, name, _symbol)| {rank, name} }
      ranked.map { |(_, _, symbol)| symbol }.uniq { |symbol| WorkspaceSymbol.key(symbol) }
    end

    # 0 when the name starts with the query, 1 when it contains it, nil
    # otherwise (and when the query is empty every name matches).
    private def rank(name : String) : Int32?
      downcased = name.downcase
      return 0 if downcased.starts_with?(@needle)
      return 1 if downcased.includes?(@needle)

      nil
    end

    private def type_symbol(type_info : TypeInfo, name : String) : LSP::SymbolInformation?
      location = type_info.name_location || type_info.location
      return unless filename = symbol_filename(location)

      range = Utils.lsp_range(file_lines(filename), location.not_nil!, name.size)
      LSP::SymbolInformation.new(
        name: name,
        kind: type_kind(type_info.kind),
        deprecated: nil,
        location: LSP::Location.new(uri: Utils.path_to_uri(filename), range: range),
        container_name: container_name(type_info.name),
      )
    end

    private def method_symbol(owner : TypeInfo?, method : MethodInfo, *, owner_label = owner.try(&.name), kind : LSP::SymbolKind? = nil) : LSP::SymbolInformation?
      location = method.name_location || method.location
      return unless filename = symbol_filename(location)

      name = method.name
      size = method.name_size > 0 ? method.name_size : name.size
      range = Utils.lsp_range(file_lines(filename), location.not_nil!, size)
      LSP::SymbolInformation.new(
        name: name,
        kind: kind || (name == "initialize" ? LSP::SymbolKind::Constructor : LSP::SymbolKind::Method),
        deprecated: nil,
        location: LSP::Location.new(uri: Utils.path_to_uri(filename), range: range),
        container_name: owner_label,
      )
    end

    # The namespace of a type name: `Marmennill::Utils` -> `Marmennill`.
    private def container_name(type_name : String) : String?
      return if type_name.starts_with?("::")

      parts = type_name.split("::")
      return if parts.size < 2

      parts[0...-1].join("::")
    end

    # The file of the symbol, when it belongs to the project sources.
    private def symbol_filename(location : Crystal::Location?) : String?
      return unless location
      return unless filename = location.original_filename

      return unless filename.starts_with?(@root_prefix) && !filename.starts_with?(@dependency_path)
      if sources = @sources
        filename if sources.has_key?(filename)
      else
        filename if File.file?(filename)
      end
    end

    private def file_lines(filename : String) : Array(String)
      if @lines.has_key?(filename)
        return @lines[filename] || [] of String
      end

      lines = (@sources.try(&.[filename]?) || File.read(filename)).lines(chomp: false)
      @lines[filename] = lines
      lines || [] of String
    end

    private def type_kind(kind : TypeKind) : LSP::SymbolKind
      case kind
      in TypeKind::Class      then LSP::SymbolKind::Class
      in TypeKind::Module     then LSP::SymbolKind::Module
      in TypeKind::Struct     then LSP::SymbolKind::Struct
      in TypeKind::Enum       then LSP::SymbolKind::Enum
      in TypeKind::Annotation then LSP::SymbolKind::Interface
      in TypeKind::Alias      then LSP::SymbolKind::TypeParameter
      in TypeKind::Lib        then LSP::SymbolKind::Interface
      in TypeKind::Constant   then LSP::SymbolKind::Constant
      in TypeKind::Unknown    then LSP::SymbolKind::Object
      end
    end
  end
end
