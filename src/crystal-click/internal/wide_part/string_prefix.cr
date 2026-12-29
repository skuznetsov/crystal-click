module CrystalClick
  class WidePart
    class PackedStringMark
      # Only the low 15 bits of each UInt64 may be set. Even 65,536
      # maximal lanes then sum to 2,147,418,112, strictly below Int32::MAX.
      # Check the OR of the original words before consulting any end.
      # Scratch ends are private until the entire length stream passes.
      private def self.vector_prefix(lengths : Bytes, ends : Slice(Int32)) : Int32
        {% if !flag?(:big_endian) && (flag?(:aarch64) || flag?(:x86_64)) %}
          return 0 unless 8 <= ends.size <= 65_536 && lengths.size == ends.size * 8
          groups = ends.size // 8
          source = lengths.to_unsafe.address
          target = ends.to_unsafe.address
          remaining = groups.to_u64
          after_source = uninitialized UInt64
          after_target = uninitialized UInt64
          after_remaining = uninitialized UInt64
          excess = uninitialized UInt64

          # Each iteration consumes exactly 64 bytes and stores 32.
          # Scan two independent four-lane vectors, then add their carries.
          {% if flag?(:aarch64) %}
            asm(
              "
              movi v4.4s, #0
              movi v5.4s, #0
              movi v6.4s, #0
              1:
                ld1 {v0.2d, v1.2d, v2.2d, v3.2d}, [$0], #64
                uzp1 v7.4s, v0.4s, v1.4s
                uzp1 v8.4s, v2.4s, v3.4s
                orr v0.16b, v0.16b, v1.16b
                orr v2.16b, v2.16b, v3.16b
                ext v9.16b, v4.16b, v7.16b, #12
                ext v10.16b, v4.16b, v8.16b, #12
                orr v0.16b, v0.16b, v2.16b
                add v7.4s, v7.4s, v9.4s
                add v8.4s, v8.4s, v10.4s
                orr v5.16b, v5.16b, v0.16b
                ext v9.16b, v4.16b, v7.16b, #8
                ext v10.16b, v4.16b, v8.16b, #8
                add v7.4s, v7.4s, v9.4s
                add v8.4s, v8.4s, v10.4s
                dup v9.4s, v7.s[3]
                add v7.4s, v7.4s, v6.4s
                add v8.4s, v8.4s, v9.4s
                dup v10.4s, v8.s[3]
                add v8.4s, v8.4s, v6.4s
                add v6.4s, v6.4s, v10.4s
                st1 {v7.4s, v8.4s}, [$1], #32
                subs $2, $2, #1
                b.ne 1b
              ushr v5.2d, v5.2d, #15
              umaxv s5, v5.4s
              umov $3, v5.d[0]
              "
              : "=&r"(after_source), "=&r"(after_target), "=&r"(after_remaining), "=r"(excess)
              : "0"(source), "1"(target), "2"(remaining)
              : "v0", "v1", "v2", "v3", "v4", "v5", "v6", "v7", "v8", "v9", "v10", "cc", "memory"
              : "volatile"
            )
          {% else %}
            asm(
              "
              pxor %xmm4, %xmm4
              pxor %xmm5, %xmm5
              1:
                movdqu ($0), %xmm0
                movdqu 16($0), %xmm1
                movdqu 32($0), %xmm2
                movdqu 48($0), %xmm3
                movdqa %xmm0, %xmm6
                movdqa %xmm2, %xmm7
                shufps $$136, %xmm1, %xmm6
                shufps $$136, %xmm3, %xmm7
                por %xmm1, %xmm0
                por %xmm3, %xmm2
                movdqa %xmm6, %xmm1
                movdqa %xmm7, %xmm3
                pslldq $$4, %xmm1
                pslldq $$4, %xmm3
                por %xmm2, %xmm0
                paddd %xmm1, %xmm6
                paddd %xmm3, %xmm7
                por %xmm0, %xmm4
                movdqa %xmm6, %xmm1
                movdqa %xmm7, %xmm3
                pslldq $$8, %xmm1
                pslldq $$8, %xmm3
                paddd %xmm1, %xmm6
                paddd %xmm3, %xmm7
                pshufd $$255, %xmm6, %xmm1
                paddd %xmm5, %xmm6
                paddd %xmm1, %xmm7
                pshufd $$255, %xmm7, %xmm3
                paddd %xmm5, %xmm7
                paddd %xmm3, %xmm5
                movdqu %xmm6, ($1)
                movdqu %xmm7, 16($1)
                addq $$64, $0
                addq $$32, $1
                decq $2
                jnz 1b
              psrlq $$15, %xmm4
              pshufd $$78, %xmm4, %xmm0
              por %xmm0, %xmm4
              movq %xmm4, $3
              "
              : "=&r"(after_source), "=&r"(after_target), "=&r"(after_remaining), "=r"(excess)
              : "0"(source), "1"(target), "2"(remaining)
              : "xmm0", "xmm1", "xmm2", "xmm3", "xmm4", "xmm5", "xmm6", "xmm7", "cc", "memory"
              : "volatile"
            )
          {% end %}

          return 0 unless excess == 0
          count = groups * 8
          # A failed limit check replays the scalar decoder to preserve
          # the first failure and its diagnostic, even on malformed data.
          return 0 unless ends[count - 1] <= MAX_STRING_RANGE_BYTES && ends[count - 1] <= MAX_DATA_FILE_BYTES
          count
        {% else %}
          0
        {% end %}
      end
    end
  end
end
