require "./parent"

class Store < Catalog::Parent
  def select_item(*, with key : String, &)
    yield key
  end

  def [](key : String) : Catalog::Entry
    Catalog::Entry.new
  end
end

class ReadOnlyStore < Catalog::Parent
end

def read(entry : Catalog::StringLabels)
  entry.label
end

store = Store.new
puts store.select_item
puts store.select_item { |key| key }
puts store.select_item(with: "named") { |key| key }
puts ReadOnlyStore.new.select_item
puts ReadOnlyStore.new.select_item(limit: 3) { |key| key }
puts store["key"].label
puts [store["key"]].map(&.label).first
puts store["key"].try &.label
puts read(store["key"])

class Processor < Catalog::Processor
  def run(store : Store)
    puts @gate.around { store["key"] }.label
    puts @gate.around { 42 }
  end
end

Processor.new.run(store)

class Ranked
  include FirstLabels
  include LastLabels
end

puts Ranked.new.rank
puts Ranked.new.rank(level: "last")
puts Ranked.new.rank(level: 3)

class Store
  def [](index : Int32) : Int32
    index
  end

  def from_parent
    select_item
  end

  def from_parent_block
    select_item { |key| key }
  end
end

puts store.from_parent
puts store.from_parent_block
puts store[12]

class KeywordStore < Catalog::Parent
  def select_item(**options : String)
    options.values.first
  end
end

puts KeywordStore.new.select_item
puts KeywordStore.new.select_item(key: "key")
