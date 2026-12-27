module CrystalClick
  # A parameter declaration or value cannot be encoded for its declared type.
  class ParameterError < Error
  end

  # A request stores the original SQL and a detached Native parameter list.
  # It does not hold a connection, query ID or execution state.
  class QueryRequest
    MAX_BYTES = 1_048_576
    # Original SQL. It may contain literals and should be handled as sensitive.
    getter sql : String
    # Optional endpoint-specific diagnostic logging negotiation.
    getter capture : Capture?
    @parameters = [] of Tuple(String, String)

    # Prepare a SELECT and bind named values to its `{name:Type}` placeholders.
    # Names and nominal types must match. Nullable placeholders accept nil or
    # the corresponding non-null type. Unused and missing parameters are
    # rejected. Passing nil as the entire parameter list skips placeholder
    # validation. SQL and encoded parameters are independently bounded.
    def initialize(@sql : String, params : P = NamedTuple.new) forall P
      raise ArgumentError.new("query too long") if @sql.bytesize > MAX_BYTES
      raise ArgumentError.new("expected SELECT") unless @sql.matches?(/\A\s*SELECT\b/i)
      {% unless P == Nil %}
        fields = placeholders
        remaining = MAX_BYTES
        {% for key in P.keys %}
          name = {{key.stringify}}
          target = fields.delete(name) || raise ParameterError.new("unused parameter #{name}")
          encoded = ParameterEncoder.encode(params[{{key.symbolize}}], target)
          remaining -= name.bytesize + encoded.bytesize
          raise ParameterError.new("parameter budget exceeded") if remaining < 0
          @parameters << {name, encoded}
        {% end %}
        raise ParameterError.new("missing parameter #{fields.first_key}") unless fields.empty?
      {% end %}
    end

    # True when this request carries at least one Native query parameter.
    def parameterized? : Bool
      !@parameters.empty?
    end

    # :nodoc:
    def parameters : Array(Tuple(String, String))
      @parameters.dup
    end

    # Report the parameter count without exposing SQL or bound values.
    def inspect(io : IO) : Nil
      io << "CrystalClick::QueryRequest(parameters=" << @parameters.size << ")"
    end

    # :nodoc:
    def with_capture(value : Capture) : QueryRequest
      copy = dup
      copy.capture = value
      copy
    end

    protected setter capture : Capture?

    # :nodoc:
    def check_diagnostic! : Nil
      placeholders(diagnostic: true)
    end

    # This scanner validates binding and diagnostic boundaries. No match ever
    # substitutes SQL. Skip string/identifier literals, comments and heredocs.
    private def placeholders(diagnostic = false) : Hash(String, String)
      fields = {} of String => String
      bytes = @sql.to_slice
      i = 0
      while i < bytes.size
        c = bytes[i]
        n = bytes[i + 1]?
        case
        when diagnostic && c == 59
          raise ArgumentError.new("expected one SELECT without a statement separator")
        when diagnostic && (c.chr.ascii_letter? || c == 95)
          start = i
          i += 1
          while i < bytes.size && (bytes[i].chr.ascii_alphanumeric? || bytes[i] == 95)
            i += 1
          end
          case @sql.byte_slice(start, i - start).upcase
          when "OUTFILE", "TEMPORARY", "FORMAT"
            raise ArgumentError.new("unsupported diagnostic context")
          end
        when c == 39 || c == 34 || c == 96
          i += 1
          loop do
            raise ParameterError.new("unterminated SQL quote") if i >= bytes.size
            b = bytes[i]
            i += 1
            if b == 92 || (b == c && bytes[i]? == c)
              i += 1
            elsif b == c
              break
            end
          end
        when (c == 45 && n == 45) || c == 35
          i = @sql.byte_index('\n', i) || bytes.size
        when c == 47 && n == 42
          i += 2
          depth = 1
          while depth > 0
            raise ParameterError.new("unterminated SQL comment") if i >= bytes.size
            if bytes[i] == 47 && bytes[i + 1]? == 42
              depth += 1
              i += 2
            elsif bytes[i] == 42 && bytes[i + 1]? == 47
              depth -= 1
              i += 2
            else
              i += 1
            end
          end
        when c == 36
          j = i + 1
          while j < bytes.size && (bytes[j].chr.ascii_alphanumeric? || bytes[j] == 95)
            j += 1
          end
          if bytes[j]? == 36
            tag = @sql.byte_slice(i, j - i + 1)
            ending = @sql.byte_index(tag, j + 1) || raise ParameterError.new("unterminated heredoc")
            i = ending + tag.bytesize
          else
            i += 1
          end
        when c == 123
          ending = @sql.byte_index('}', i + 1) || raise ParameterError.new("unterminated parameter")
          inside = @sql.byte_slice(i + 1, ending - i - 1)
          match = /\A\s*([A-Za-z_][A-Za-z_0-9]*)\s*:\s*([^{}]+)\z/.match(inside)
          raise ParameterError.new("invalid parameter declaration") unless match
          name = match[1]
          raise ParameterError.new("reserved query parameter") if name == "_request_body"
          if name.bytesize > 65_536 || match[2].matches?(/[A-Za-z0-9_]\s+[A-Za-z0-9_]/)
            raise ParameterError.new("invalid parameter declaration")
          end
          type = match[2].gsub(/\s+/, "").gsub(",", ", ")
          unless ColumnType.values.any? { |t| t.type_name == type }
            raise ParameterError.new("unsupported parameter type for #{name}")
          end
          if (previous = fields[name]?) && previous != type
            raise ParameterError.new("inconsistent parameter type for #{name}")
          end
          fields[name] = type
          i = ending + 1
        else
          i += 1
        end
      end
      fields
    end
  end

  # :nodoc:
  # The Native CUSTOM field is a quoted string. ClickHouse unquotes it
  # first, then the declared type parses the inner escaped text.
  module ParameterEncoder
    private HEX = "0123456789abcdef"

    def self.encode(value, target : String) : String
      if value.nil?
        raise ParameterError.new("NULL requires Nullable") unless target.starts_with?("Nullable(")
        return "'\\\\N'"
      end
      expected = target.starts_with?("Nullable(") ? target[9...-1] : target
      actual = Mapping.type_name(value.class)
      unless actual == expected || (value.is_a?(Bytes) && expected == "String")
        raise ParameterError.new("expected #{target}, got #{actual}")
      end
      String.build do |io|
        io << '\''
        case value
        when String
          escaped(io, value.to_slice)
        when Bytes
          expected == "String" ? escaped(io, value) : sequence(io, value)
        when Array(Tuple(String, UInt64)), Array(Tuple(String, String))
          io << '{'
          value.each_with_index do |pair, i|
            io << ',' if i > 0
            element(io, pair[0])
            io << ':'
            element(io, pair[1])
          end
          io << '}'
        when Array
          sequence(io, value)
        else
          element(io, value)
        end
        io << '\''
        check(io)
      end
    rescue ex : MappingError
      raise ParameterError.new("unsupported query parameter type", cause: ex)
    end

    private def self.sequence(io, value) : Nil
      io << '['
      value.each_with_index do |item, i|
        io << ',' if i > 0
        element(io, item)
      end
      io << ']'
    end

    private def self.element(io, item) : Nil
      case item
      when String
        io << "\\'"
        escaped(io, item.to_slice)
        io << "\\'"
      when Float
        raise ParameterError.new("non-finite floating point parameter") unless item.finite?
        io << item
      when Int, Bool
        io << item
      else
        raise ParameterError.new("unsupported parameter element")
      end
      check(io)
    end

    private def self.escaped(io, bytes : Bytes) : Nil
      bytes.each do |b|
        if 32 <= b < 127 && b != 39 && b != 92
          io.write_byte(b)
        else
          io << "\\\\x"
          io.write_byte(HEX.byte_at(b >> 4))
          io.write_byte(HEX.byte_at(b & 15))
        end
        check(io)
      end
    end

    private def self.check(io) : Nil
      raise ParameterError.new("parameter budget exceeded") if io.bytesize > QueryRequest::MAX_BYTES
    end
  end
end
