require "./base"

class Sub
  def extra : Int32
    1
  end
end

puts Sub.new.to_s
