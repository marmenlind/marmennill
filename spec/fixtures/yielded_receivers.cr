require "uri/params"

class Printer
  class Nib
    def mark
      "fine"
    end
  end

  class Broad
    def mark
      "broad"
    end
  end

  def self.select_ink(number : Int32, & : Nib, Broad ->)
    yield Nib.new, Broad.new
  end

  def self.select_ink(text : String, & : Broad, Nib ->)
    yield Broad.new, Nib.new
  end

  def select_ink(number : Int32, & : Broad, Nib ->)
    yield Broad.new, Nib.new
  end

  def self.uncap(kind : Int32, &)
    nib = Nib.new
    yield nib
    nib.mark
  end

  def self.uncap(kind : String, &)
    yield Broad.new
  end

  def self.write(kind = 0, &)
    uncap(kind) { |tip| yield tip }
  end
end

class Press < Printer
  class Nib
    def mark
      "decoy"
    end
  end
end

module Studio
  class Nib
    def mark
      "decoy"
    end
  end

  def self.print
    Press.select_ink(1) do |tip, spare|
      puts tip.mark
      Press.write("wide") { |tip| puts tip.mark }
      puts spare.mark
      puts tip.mark
    end
    Printer.new.select_ink(1) { |ink, _| puts ink.mark }
    Press.write { |nib| puts nib.mark }
  end
end

Studio.print
URI::Params.build do |params|
  puts typeof(params)
  params.add("x", "y")
end
String.build do |stream|
  puts typeof(stream)
  stream << "a" << 1
end
