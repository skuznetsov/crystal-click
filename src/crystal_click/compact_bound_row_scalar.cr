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
        index = first
        while index < finish
          {% for i in 0...n %}
            scalar{{i}}.write(output, index)
          {% end %}
          index += 1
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
