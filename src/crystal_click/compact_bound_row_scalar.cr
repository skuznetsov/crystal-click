require "./compact_columnar_row_buffer"

module CrystalClick
  # A stack-only binding into the mark's validated lanes. No pointer survives
  # this write, including when the sink raises or reenters the serializer.
  private struct CompactBoundRowScalar
    def initialize(@data : Pointer(UInt8), @width : Int32, @nulls = Pointer(UInt8).null)
    end

    @[AlwaysInline]
    def write(output : Pointer(CompactColumnarRowBuffer), occurrence : Int32) : Nil
      unless @nulls.null?
        flag = (@nulls + occurrence).value
        output.value.byte(flag)
        return if flag == 1_u8
      end
      output.value.scalar(@data + occurrence.to_i64 * @width, @width)
    end

    # Include the flag even when an occurrence omits its value.
    def reservation_width : Int32
      case @width
      when 1, 2, 4, 8 then @width + (@nulls.null? ? 0 : 1)
      else
        raise CorruptPartError.new("Invalid Compact columnar numeric width")
      end
    end

    @[AlwaysInline]
    def write_direct(dest : Pointer(UInt8), occurrence : Int32) : Pointer(UInt8)
      unless @nulls.null?
        flag = (@nulls + occurrence).value
        dest.value = flag
        dest += 1
        return dest if flag == 1_u8
      end
      source = @data + occurrence.to_i64 * @width
      case @width
      when 1 then dest.copy_from(source, 1)
      when 2 then dest.copy_from(source, 2)
      when 4 then dest.copy_from(source, 4)
      when 8 then dest.copy_from(source, 8)
      else
        raise CorruptPartError.new("Invalid Compact columnar numeric width")
      end
      dest + @width
    end

    # Hoist short runs out of the element loop. Longer runs keep the same
    # bindings and iterate their fields without dispatching on opcodes.
    {% for n in 1..4 %}
      private def self.write_run_{{n}}(
        output : Pointer(CompactColumnarRowBuffer), scalars : Pointer(CompactBoundRowScalar),
        first : Int32, finish : Int32,
      ) : Nil
        {% for i in 0...n %}
          scalar{{i}} = scalars[{{i}}]
        {% end %}
        row_width = 0_i32
        {% for i in 0...n %}
          row_width += scalar{{i}}.reservation_width
        {% end %}
        index = first
        while index < finish
          capacity = output.value.group_capacity(row_width)
          if capacity == 0
            while index < finish
              {% for i in 0...n %}
                scalar{{i}}.write(output, index)
              {% end %}
              index += 1
            end
            break
          end
          group_end = index + Math.min(capacity, finish - index)
          start = output.value.group_cursor
          dest = start
          while index < group_end
            {% for i in 0...n %}
              dest = scalar{{i}}.write_direct(dest, index)
            {% end %}
            index += 1
          end
          output.value.commit_group(start, dest)
        end
        nil
      end
    {% end %}

    def self.write_run(
      output : Pointer(CompactColumnarRowBuffer), scalars : Pointer(CompactBoundRowScalar),
      count : Int32, first : Int32, finish : Int32,
    ) : Nil
      case count
      when 1 then write_run_1(output, scalars, first, finish)
      when 2 then write_run_2(output, scalars, first, finish)
      when 3 then write_run_3(output, scalars, first, finish)
      when 4 then write_run_4(output, scalars, first, finish)
      else
        index = first
        while index < finish
          field = 0_i32
          while field < count
            scalars[field].write(output, index)
            field += 1
          end
          index += 1
        end
      end
      nil
    end
  end
end
