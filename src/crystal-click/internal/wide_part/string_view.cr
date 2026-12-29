module CrystalClick
  # A binary ClickHouse String backed by the private decoded mark. Retaining
  # this value keeps the payload alive. Use to_s or to_bytes for a detached copy.
  # Positions and lengths are in bytes, regardless of UTF-8 validity.
  struct ReadOnlyString
    getter bytesize : Int32

    # :nodoc:
    def initialize(@payload : Bytes, @start : Int32, @bytesize : Int32)
      if @start < 0 || @bytesize < 0 || @start > @payload.size || @bytesize > @payload.size - @start
        raise BoundsError.new("String bytes are outside the decoded payload")
      end
    end

    def empty? : Bool
      @bytesize == 0
    end

    def [](index : Int) : UInt8
      raise BoundsError.new("String byte index out of range") unless 0 <= index < @bytesize
      @payload[@start + index.to_i]
    end

    def each_byte(& : UInt8 ->) : Nil
      span.each { |byte| yield byte }
    end

    def bytes_equal?(other : Bytes) : Bool
      span == other
    end

    def bytes_equal?(other : String) : Bool
      bytes_equal?(other.to_slice)
    end

    def ==(other : self) : Bool
      other.bytes_equal?(span)
    end

    def hash(hasher)
      hasher = @bytesize.hash(hasher)
      each_byte { |byte| hasher = byte.hash(hasher) }
      hasher
    end

    def to_bytes : Bytes
      span.dup
    end

    def to_s : String
      String.new(span)
    end

    # An arbitrary IO can retain or change the slice passed to write.
    def to_s(io : IO) : Nil
      io << to_s
    end

    def inspect(io : IO) : Nil
      to_s.inspect(io)
    end

    private def span : Bytes
      @payload[@start, @bytesize]
    end
  end

  # A window into the original split String column. No row objects are
  # allocated on access. Changing slots in strings_for cannot change this view.
  struct WideStringView
    include Enumerable(ReadOnlyString)

    getter size : Int32

    # :nodoc:
    def initialize(@mark : WidePart::PackedStringMark, @offset : Int32, @size : Int32)
      if @offset < 0 || @size < 0 || @offset > @mark.size || @size > @mark.size - @offset
        raise BoundsError.new("String callback window is outside its selected mark")
      end
    end

    def [](index : Int) : ReadOnlyString
      raise BoundsError.new("String row index out of range") unless 0 <= index < @size
      @mark.read_only_string(@offset + index.to_i)
    end

    # Binary equality of every row in order. Mark origins and the bytes
    # before or after the two windows do not participate in the comparison.
    def bytes_equal?(other : self) : Bool
      return false unless @size == other.size
      @mark.same_string_window?(@offset, other.@mark, other.@offset, @size)
    end

    def each(& : ReadOnlyString ->) : Nil
      @size.times { |i| yield self[i] }
    end

    def inspect(io : IO) : Nil
      io << "CrystalClick::WideStringView(size=" << size << ')'
    end

    def to_s(io : IO) : Nil
      inspect(io)
    end
  end
end
