require "spec"
require "../../src/marmennill/requires"
require "../../src/marmennill/main"

describe Marmennill::Lightweight::Inference do
  it "seeds each call in its own branch and dispatch context" do
    source = <<-CRYSTAL
      abstract class Event
      end

      class Intended < Event
        def marker
          1
        end
      end

      class Decoy < Event
        def marker
          2
        end
      end

      class Remote
      end

      class Worker
        def consume(payload)
          remote_payload = payload
        end

        def route
          consume(Remote.new)
        end
      end

      class Router
        SELECTED = Intended.new

        def initialize(@worker : Worker)
        end

        def route(value : Intended)
          case value
          when Decoy, SELECTED
            consume(value)
          end
          @worker.consume(Remote.new)
          consume(Remote.new, 0)
          Router.consume(Remote.new)
        end

        def dispatch(event)
          case event
          when Intended
            forward(event)
          when Decoy
            forward(event)
          end
        end

        def combined(event : Event | String)
          case event
          when Intended, String
            multiple(event)
          end
        end

        def literals(value : Intended)
          case value
          when Decoy, /anything/
            with_value(value)
          end
        end

        def untyped(value)
          case value
          when Decoy, SELECTED
            inside(value)
          end
          case value
          when Decoy
            selected = value
          end
          after_case(value)
        end

        def start
          untyped(SELECTED)
        end

        def inside(payload)
          forwarded_mixed = payload
        end

        def after_case(payload)
          joined_subject = payload
        end

        def exclude(value : Intended | Decoy)
          case value
          when Decoy
            return
          else
            complement(value)
          end
        end

        def complement(payload)
          remaining_subject = payload
        end

        def consume(payload)
          payload.marker
        end

        def self.consume(payload)
          class_payload = payload
        end

        def consume(payload, tag)
          other_arity = payload
        end

        def forward(payload)
          both_branches = payload
        end

        def multiple(payload)
          multiple_patterns = payload
        end

        def with_value(payload)
          mixed_value = payload
        end
      end
      CRYSTAL
    path = "/tmp/call_site_inference.cr"
    index = Marmennill::Lightweight::Index.from_source(source, path).not_nil!
    prelude = Marmennill::Lightweight::PreludeIndex.early_source_index_for_test
    query = Marmennill::Lightweight::Query.new(index, secondary: prelude)
    lines = source.lines
    {
      "payload.marker"    => ["Intended"],
      "both_branches"     => ["Decoy", "Intended"],
      "remote_payload"    => ["Remote"],
      "other_arity"       => ["Remote"],
      "class_payload"     => ["Remote"],
      "multiple_patterns" => ["Intended", "String"],
      "mixed_value"       => ["Intended"],
      "forwarded_mixed"   => ["Intended"],
      "joined_subject"    => ["Intended"],
      "remaining_subject" => ["Intended"],
    }.each do |fragment, types|
      row = lines.index!(&.includes?(fragment))
      inference = Marmennill::Lightweight::Inference.for(source, row + 1, lines[row].index!("payload") + 1, query).not_nil!
      inference.types_for("payload").sort.should eq(types), fragment
    end

    row = lines.index!(&.includes?("payload.marker"))
    locations = Marmennill::Lightweight::Definitions.definitions(source, Marmennill::Utils.parse_file_uri(path), row, lines[row].index!("marker"), query)
    locations.not_nil!.map(&.range.start.line).should eq([lines.index!(&.includes?("def marker"))])
  end

  it "keeps identical calls across reassignments and binds named arguments by external name" do
    source = <<-CRYSTAL
      def gather(label payload, unused = nil)
        payload
      end

      def run
        value = "text"
        gather(label: value)
        value = 2
        gather(label: value)
      end
      CRYSTAL
    index = Marmennill::Lightweight::Index.from_source(source, "/tmp/gather.cr").not_nil!
    query = Marmennill::Lightweight::Query.new(index)
    Marmennill::Lightweight::Inference.for(source, 2, 4, query).not_nil!.types_for("payload").sort.should eq(["Int32", "String"])
  end
end
