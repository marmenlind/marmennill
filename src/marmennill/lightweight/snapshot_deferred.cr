abstract class Marmennill::Lightweight::SnapshotCodec::Deferred(T)
  @value : T?
  @lock = Mutex.new

  def self.snapshot_width
    Marmennill::Lightweight::SnapshotCodec::Reader.width(T)
  end

  def self.read_snapshot(reader)
    reader.defer(T)
  end

  def get : T
    get { }
  end

  def get(&) : T
    @lock.synchronize do
      @value ||= begin
        value = decode
        yield value
        value
      end
    end
  end

  protected abstract def decode : T
end
