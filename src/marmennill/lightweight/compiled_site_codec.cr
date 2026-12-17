require "./snapshot_codec"

module Marmennill::Lightweight
  class CompiledSiteIndex
    struct VariantData(T)
      include SnapshotCodec::Value

      def map_definitions(&block : T -> U) : VariantData(U) forall U
        VariantData(U).new(role, name, type_id, owner, class_method, signature, parameters, substitution,
          receiver, receiver_exact, macro_origin, expanded, doc, definitions.try(&block))
      end
    end

    private alias StoredVariant = VariantData(UInt32)

    def write_snapshot(writer)
      writer.write(@strings, typeof(@strings))
      writer.write(@files, typeof(@files))
      writer.write(@types, typeof(@types))
      writer.write(@sites, typeof(@sites))

      # Array equality preserves order. Hash iteration preserves first use,
      # so even ID zero can denote a present (possibly empty) target list.
      ids = {} of Array(Span) => UInt32
      @variants.each do |variant|
        if list = variant.definitions
          ids[list] ||= ids.size.to_u32
        end
      end
      writer.write_count(ids.size)
      ids.each_key { |list| writer.write(list, Array(Span)) }
      writer.write_count(@variants.size)
      @variants.each do |variant|
        writer.write(variant.map_definitions { |list| ids[list] }, StoredVariant)
      end
      writer.write(@scopes, typeof(@scopes))
    end

    private def self.each_variant(reader, list_count, &)
      reader.each_item(StoredVariant) do
        variant = reader.read(StoredVariant)
        if (id = variant.definitions) && id >= list_count
          raise ArgumentError.new("Invalid definition list ID")
        end
        yield variant
      end
    end

    def self.read_snapshot(reader)
      strings = reader.read(Hash(UInt32, String))
      files = reader.read(Hash(String, UInt32))
      types = reader.read(Array(TypeFact))
      sites = reader.read(Hash(UInt32, Array(Site)))
      lists = reader.read(Array(Array(Span)))
      variants = [] of Variant
      each_variant(reader, lists.size) do |variant|
        # Internal lists can share storage. Lookup returns a copy per variant.
        variants << variant.map_definitions { |id| lists[id] }
      end
      scopes = reader.read(Hash(UInt32, Array(Scope)))
      new(strings, files, types, sites, variants, scopes)
    end

    def self.validate_snapshot(reader)
      reader.validate(Hash(UInt32, String))
      reader.validate(Hash(String, UInt32))
      reader.validate(Array(TypeFact))
      reader.validate(Hash(UInt32, Array(Site)))
      count = reader.each_item(Array(Span)) { reader.validate(Array(Span)) }
      each_variant(reader, count) { }
      reader.validate(Hash(UInt32, Array(Scope)))
    end
  end
end
