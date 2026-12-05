class ParentEvent
  def label
    1
  end
end

class ChildEvent < ParentEvent
  def label
    2
  end
end

class GrandchildEvent < ChildEvent
  def label
    3
  end
end

class Envelope(K, V)
  def initialize(@item : V, key : K)
    @entries = {key => @item}
  end

  def visit(&)
    @entries.each { |key, entry| yield key, entry }
    pairs = Hash(K, V).new
    pairs
  end

  def tags(value : V, & : V -> T) forall T
    yield value
    tags = [] of T
    tags
  end

  def shadow(value : V, & : V -> V) forall V
    yield value
    result = [] of V
    result
  end
end

class NeverBuilt(T)
  def initialize(@value : T)
  end

  def read
    @value
  end
end

class Dispatch
  def self.use(input : ParentEvent)
    input.label
  end

  def self.use(input : Nil)
    input
  end
end

left = Envelope(Int32, String).new("first", 1)
right = Envelope(Char, Bool).new(true, 'b')
left.visit { |_, entry| entry }
right.visit { |_, entry| entry }
left.tags("item") { 1_i64 }
left.shadow(42) { |i| i }
Dispatch.use(ChildEvent.new)
Dispatch.use(nil)
