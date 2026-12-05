class Label
end

module Shelf
  class Label
  end

  class Box(T)
    @counts = Hash(T, UInt8).new

    def initialize(@item : T)
      @counts[@item] = 1_u8
    end

    def item : T
      @item
    end

    def echo(value : U) : U forall U
      value
    end

    def echo(flag : Bool, value : Bool) : Bool
      flag && value
    end

    def echo(mode : Int32 | Symbol, value : U) : U forall U
      value
    end

    def rebind(&block : T -> T) : Box(T) forall T
      Box(T).new(block.call(@item))
    end

    def unpack(& : T -> Box(U)) : Box(U) forall U
      yield @item
    end

    def stable(& : T -> Label) : Box(::Label) forall Label
      yield @item
      Box(::Label).new(::Label.new)
    end

    def labels
      @counts.each { |entry, count| entry }
    end

    def labels(mode : Bool)
      @counts.each { |unbound, count| unbound }
    end

    def labels(mode : Symbol)
      @counts.each { |only, count| only }
    end

    def convert(mode : Int32 | Symbol, &block : T -> U) : Box(U) forall U
      Box(U).new(block.call(@item))
    end

    def convert(mode : Char, &block : T -> U) : Array(U) forall U
      [block.call(@item)]
    end

    def convert(mode : Bool, & : Bool -> U) : Array(U) forall U
      [yield mode]
    end
  end
end

class CountBox < Shelf::Box(Int64)
end

class TextBox < Shelf::Box(String)
  def convert(mode : Float64, & : Float64 -> U) : Array(U) forall U
    [yield mode]
  end
end

def try_control(maybe : String?, concrete : String)
  tried = maybe.try { |val| val.to_s }
  short_tried = maybe.try(&.size)
  plain_tried = concrete.try { |val| val.size }
  {tried, short_tried, plain_tried}
end

numbers = Shelf::Box.new(1)
words = Shelf::Box.new("x")
selector = ARGV.empty? ? 1 : :alt
echoed_str = numbers.echo("text")
echoed_int = words.echo(selector, 42)
labeled = numbers.convert(selector) { |number| Label.new }
sized = words.convert(selector, &.size)
again = words.convert(selector) { |number| number }
mixed = words.convert(0) { |word| ARGV.empty? ? 1 : word }
choice = ARGV.empty? ? 'x' : 0
chosen = words.convert(choice) { |element| element }
printer = ->(value : Int32) { "printed" }
via_proc = numbers.convert(selector, &printer)
nested = words.unpack { |word| Shelf::Box.new(1) }
inherited = TextBox.new("x").convert(selector, &.size)
stable = words.stable { true }
captured = numbers.rebind { |number| number.to_s }
flagged = numbers.rebind { |number| true }
maybe = words.convert(0) { |word| word if ARGV.empty? }
mapped_list = [1, 2].map(&.to_s)
CountBox.new(1_i64).labels
numbers.labels
words.labels
words.labels(:only)
try_control(ARGV.first?, "ok")
puts typeof(labeled)
puts typeof(sized)
puts typeof(mixed)
puts typeof(chosen)
puts typeof(echoed_str)
puts typeof(echoed_int)
puts typeof(mapped_list)
