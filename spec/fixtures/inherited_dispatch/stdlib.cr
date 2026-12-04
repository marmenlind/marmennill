require "json"
class PendingStore
  @change_lock = Mutex.new
  @pending = Hash(String, Array(String)).new

  def wait(key : String)
    pending = @change_lock.synchronize { @pending[key]?.try &.dup }
    pending.try &.each(&.size)
    pending.try &.each
  end
end
parsed = JSON.parse(%({"name":"one","tags":["two"]}))
puts parsed["name"].as_s
puts parsed["tags"].as_a.map(&.as_s).first
PendingStore.new.wait("missing")

def visit(items : Array(String), lock : Mutex, entry : JSON::Any)
  (items).each { |item| puts item }
  items
    .dup
    .each { |item| puts item }
  (lock).synchronize { puts "locked" }
  lock
    .itself
    .synchronize { puts "locked" }
  puts (entry).as_s
  puts entry
    .itself
    .as_s
end

visit(["item"], Mutex.new, parsed["name"])
