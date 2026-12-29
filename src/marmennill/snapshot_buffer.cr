require "c/stdlib"

class Marmennill::SnapshotBuffer
  @native = false

  def initialize(@bytes : Bytes? = nil)
  end

  def allocate(size : Int32) : Bytes
    raise ArgumentError.new("Invalid snapshot allocation") if @bytes || size <= 0
    ptr = LibC.malloc(LibC::SizeT.new(size))
    raise "Could not allocate #{size} bytes for worker snapshot" if ptr.null?
    @native = true
    @bytes = Bytes.new(ptr.as(UInt8*), size)
  end

  def to_slice : Bytes
    @bytes || raise IO::Error.new("Snapshot buffer is not open")
  end

  delegate size, empty?, to: to_slice

  def dup
    {% raise "Can't dup {{@type}}" %}
  end

  def close : Nil
    return unless bytes = @bytes
    @bytes = nil
    LibC.free(bytes.to_unsafe) if @native
  end

  def finalize
    close
  end
end
