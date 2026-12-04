module Catalog
  module Impl
    module Labels(T)
      def label : T
        "entry"
      end
    end

    class Entry
      include Labels(String)
    end
  end

  alias Entry = Impl::Entry
  alias StringLabels = Impl::Labels(String)

  class Parent
    def select_item(limit = 2)
      "plain#{limit}"
    end

    def select_item(limit = 2, &)
      yield "block#{limit}"
    end
  end
end

class Catalog::Gate
  def around(&)
    begin
      yield
    ensure
      finish
    end
  end

  def finish
  end
end

class Catalog::Processor
  @gate = Catalog::Gate.new
end

module FirstLabels
  def rank(level = 1)
    "first#{level}"
  end
end

module LastLabels
  def rank(*, level : String)
    level
  end
end
