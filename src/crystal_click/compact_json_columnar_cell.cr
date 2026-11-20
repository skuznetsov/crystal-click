module CrystalClick
  # One sparse Compact JSON output cell. Top-level Strings from prepared Copy
  # or ordinary String lanes retain an inline read-only span. Columnar Dynamic
  # Bool values also retain their scalar inline and materialize an owned value
  # only when requested; other values keep their BinaryValue representation.
  struct CompactJsonColumnarCell
    STRING_TYPE = BinaryDataType.primitive("String")
    BOOL_TYPE   = BinaryDataType.primitive("Bool")

    @value : BinaryValue | Bytes | Bool

    private def initialize(@value : BinaryValue | Bytes | Bool)
    end

    def self.owned(value : BinaryValue) : CompactJsonColumnarCell
      new(value)
    end

    # Keep the exact span from its immutable prepared input owner. The batch
    # consumer must finish reading it before that owner is released.
    def self.borrowed_string(bytes : Bytes) : CompactJsonColumnarCell
      readonly = Bytes.new(bytes.to_unsafe, bytes.size, read_only: true)
      new(readonly)
    end

    # Retain a top-level Dynamic Bool without exposing the decoder's reusable
    # immutable cache objects through the public column value API.
    def self.bool(value : Bool) : CompactJsonColumnarCell
      new(value)
    end

    def type : BinaryDataType
      case value = @value
      when BinaryValue
        value.type
      when Bytes
        STRING_TYPE
      when Bool
        BOOL_TYPE
      else
        raise "invalid Compact JSON column cell representation"
      end
    end

    def is_null? : Bool
      case value = @value
      when BinaryValue
        value.is_null?
      when Bytes
        false
      when Bool
        false
      else
        raise "invalid Compact JSON column cell representation"
      end
    end

    # Materialize an owned value for the established public row/value API.
    # Borrowed lane bytes are copied only when a caller requests this view or
    # when a detached snapshot is made.
    def materialize : BinaryValue
      case value = @value
      when BinaryValue
        value
      when Bytes
        BinaryValue.string(STRING_TYPE, value)
      when Bool
        BinaryValue.bool(BOOL_TYPE, value)
      else
        raise "invalid Compact JSON column cell representation"
      end
    end

    # This read-only span borrows a prepared Copy or ordinary String lane.
    # Consume it inside a `with_cell_at` callback before resetting the batch
    # or releasing its prepared input owner.
    def borrowed_string_bytes? : Bytes?
      case value = @value
      when BinaryValue
        nil
      when Bytes
        value
      else
        nil
      end
    end

    # Internal allocation-free scalar view for callers that can consume a Bool
    # directly. A value of false is distinguished from a non-Bool cell by nil.
    def bool_value? : Bool?
      @value.as?(Bool)
    end

    # :nodoc:
    def owned_value? : BinaryValue?
      @value.as?(BinaryValue)
    end
  end
end
