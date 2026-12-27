"""Finite, deterministic MergeTree type witnesses for the S9 benchmark.

Each expression uses the UInt64 `number` supplied by numbers(). The table
has a UInt64 primary key and a single value column named `v`. These are
measurement candidates. Reader and physical-layout admission are checked by
the benchmark for each generated part.

Use flatten_nested=0 and allow_suspicious_low_cardinality_types=1 as query
settings when creating, inserting and reading. The tested ClickHouse builds
have the relevant experimental type switches enabled without explicit flags.
"""

from dataclasses import dataclass


@dataclass(frozen=True)
class Case:
    key: str
    sql_type: str
    expression: str
    projection: str = "v"
    settings: str = ""


def cast(expression: str, sql_type: str) -> str:
    return f"CAST({expression} AS {sql_type})"


def numeric_cases() -> tuple[Case, ...]:
    result = []
    for signed in (False, True):
        for bits in (8, 16, 32, 64, 128, 256):
            name = f"{'Int' if signed else 'UInt'}{bits}"
            # Exercise high limbs in wide integers as well as signed values.
            if bits > 64:
                base = f"bitShiftLeft(to{name}(1), {bits - 12})"
                value = (f"if(number % 2 = 0, -{base}, {base}) + "
                         f"to{name}(number % 251)") if signed else f"{base} + to{name}(number % 251)"
            elif signed:
                value = f"toInt64(number % 101) - 50"
            else:
                value = f"number % 251"
            result.append(Case(name.lower(), name, cast(value, name)))
    for name in ("Float32", "Float64", "BFloat16"):
        result.append(Case(name.lower(), name, cast("(toInt64(number % 97) - 48) / 8", name)))
    result.append(Case("bool", "Bool", cast("number % 3 = 0", "Bool")))
    return tuple(result)


def scalar_cases() -> tuple[Case, ...]:
    result = [
        Case("string", "String", "concat('row-', toString(number), char(0), if(number % 2 = 0, 'λ', 'xyz'))"),
        Case("date", "Date", "toDate('2020-01-01') + toUInt16(number % 1000)"),
        Case("date32", "Date32", cast("toInt64(number % 1000) - 500", "Date32")),
        Case("datetime", "DateTime", "toDateTime(1609459200 + number % 100000)"),
        Case("datetime_utc", "DateTime('UTC')", "toDateTime(1609459200 + number % 100000, 'UTC')"),
        Case("datetime64_s3", "DateTime64(3)", "toDateTime64(concat('2020-01-01 00:00:', toString(10 + number % 50), '.125'), 3, 'UTC')"),
        Case("datetime64_s9_utc", "DateTime64(9, 'UTC')", "toDateTime64(concat('2020-01-01 00:00:', toString(10 + number % 50), '.123456789'), 9, 'UTC')"),
        Case("time", "Time", cast("toInt64(number % 86400) - 43200", "Time")),
        Case("time64_s3", "Time64(3)", cast("concat(if(number % 2 = 0, '-', ''), toString(number % 59), '.125')", "Time64(3)")),
        Case("time64_s9", "Time64(9)", cast("concat(if(number % 2 = 0, '-', ''), toString(number % 59), '.123456789')", "Time64(9)")),
        Case("uuid", "UUID", "toUUID(concat('01234567-89ab-cdef-0123-', leftPad(toString(number % 1000000000000), 12, '0')))"),
        Case("ipv4", "IPv4", "toIPv4(toUInt32(167772160 + number % 65536))"),
        Case("ipv6", "IPv6", "toIPv6(concat('2001:db8::', toString(number % 255)))"),
    ]
    for width in (1, 3, 8, 32, 255):
        name = f"FixedString({width})"
        value = f"substring(concat(toString(number), 'abcdefghijklmnopqrstuvwxyz'), 1, {width})"
        result.append(Case(f"fixedstring{width}", name, cast(value, name)))
    for precision, scale in ((9, 3), (18, 4), (38, 5), (76, 7)):
        name = f"Decimal({precision}, {scale})"
        value = "concat(if(number % 2 = 0, '-', ''), toString(number % 97), '.125')"
        result.append(Case(f"decimal_p{precision}_s{scale}", name, cast(value, name)))
    for width, values in ((8, "'red' = -1, 'green' = 2, 'blue' = 7"),
                          (16, "'red' = -300, 'green' = 2, 'blue' = 300")):
        name = f"Enum{width}({values})"
        value = "multiIf(number % 3 = 0, 'red', number % 3 = 1, 'green', 'blue')"
        result.append(Case(f"enum{width}", name, cast(value, name)))
    for unit in ("Nanosecond", "Microsecond", "Millisecond", "Second", "Minute",
                 "Hour", "Day", "Week", "Month", "Quarter", "Year"):
        result.append(Case(f"interval_{unit.lower()}", f"Interval{unit}",
                           f"toInterval{unit}(toInt64(number % 101) - 50)"))
    return tuple(result)


def container_cases() -> tuple[Case, ...]:
    return (
        Case("nullable_int64", "Nullable(Int64)",
             cast("if(number % 3 = 0, NULL, toInt64(number % 101) - 50)", "Nullable(Int64)")),
        Case("nullable_string", "Nullable(String)",
             cast("if(number % 3 = 0, NULL, concat('n', toString(number)))", "Nullable(String)")),
        Case("low_cardinality_string", "LowCardinality(String)",
             "toLowCardinality(concat('label-', toString(number % 17)))"),
        Case("low_cardinality_nullable_string", "LowCardinality(Nullable(String))",
             "toLowCardinality(if(number % 5 = 0, NULL, concat('label-', toString(number % 17))))"),
        Case("low_cardinality_uint64", "LowCardinality(UInt64)",
             "toLowCardinality(toUInt64(number % 17))"),
        Case("low_cardinality_nullable_uint64", "LowCardinality(Nullable(UInt64))",
             "toLowCardinality(if(number % 5 = 0, NULL, toUInt64(number % 17)))"),
        Case("array_uint64", "Array(UInt64)",
             "arrayMap(i -> toUInt64(number + i), range(number % 5))"),
        Case("array_nullable_int64", "Array(Nullable(Int64))",
             "arrayMap(i -> if(i % 3 = 0, NULL, toInt64(number + i) - 50), range(number % 5))"),
        Case("array_array_string", "Array(Array(String))",
             "arrayMap(i -> arrayMap(j -> concat(toString(number), ':', toString(i), ':', toString(j)), range(i % 3)), range(number % 4))"),
        Case("tuple", "Tuple(UInt64, String, Nullable(Int32))",
             "tuple(number, concat('t', toString(number)), if(number % 3 = 0, NULL, toInt32(number % 101) - 50))"),
        Case("named_tuple", "Tuple(id UInt64, labels Array(String))",
             "tuple(number, arrayMap(i -> concat('v', toString(number + i)), range(number % 4)))"),
        Case("map_string_nullable_int64", "Map(String, Nullable(Int64))",
             "mapFromArrays(arrayMap(i -> concat('k', toString(i)), range(number % 4)), arrayMap(i -> if(i % 2 = 0, NULL, toInt64(number + i) - 50), range(number % 4)))"),
        Case("array_tuple", "Array(Tuple(id UInt64, label String))",
             "arrayMap(i -> tuple(toUInt64(number + i), concat('a', toString(i))), range(number % 4))"),
        Case("array_nullable_decimal", "Array(Nullable(Decimal(18, 4)))",
             "arrayMap(i -> CAST(if(i % 3 = 0, NULL, toString(number + i)) AS Nullable(Decimal(18, 4))), range(number % 4))"),
        Case("nested", "Nested(id UInt64, label String, score Nullable(Int32))",
             cast("arrayMap(i -> tuple(toUInt64(number + i), concat('n', toString(i)), if(i % 3 = 0, NULL, toInt32(number + i) - 50)), range(number % 4))",
                  "Nested(id UInt64, label String, score Nullable(Int32))")),
    )


def special_cases() -> tuple[Case, ...]:
    variant = "Variant(String, UInt64)"
    dynamic = "Dynamic"
    # Pin the shared-data layout and bucket count understood by both readers.
    json_settings = (", object_serialization_version='v3', object_shared_data_serialization_version='map', "
                     "object_shared_data_serialization_version_for_zero_level_parts='map', "
                     "object_shared_data_buckets_for_compact_part=1, string_serialization_version='single_stream', "
                     "dynamic_serialization_version='v3', use_compact_variant_discriminators_serialization=0")
    # RowBinary iterates a hash table for dynamic paths. One dynamic path
    # makes its order deterministic across ClickHouse builds and platforms.
    mixed = "multiIf(number % 3 = 0, 'null', number % 3 = 1, toString(number), '\"text\"')"
    json_value = "concat('{\"mixed\":', " + mixed + ", '}')"
    typed_json = "concat('{\"id\":', toString(number), ',\"mixed\":', " + mixed + ", '}')"
    result = [
        Case("variant", variant,
             f"multiIf(number % 3 = 0, CAST(NULL AS {variant}), number % 3 = 1, CAST(toString(number) AS {variant}), CAST(number AS {variant}))",
             settings=", use_compact_variant_discriminators_serialization=0"),
        Case("dynamic", dynamic,
             f"multiIf(number % 3 = 0, CAST(NULL AS {dynamic}), number % 3 = 1, CAST(toString(number) AS {dynamic}), CAST(number AS {dynamic}))"),
        Case("json", "JSON", cast(json_value, "JSON"), settings=json_settings),
        Case("json_typed", "JSON(max_dynamic_paths=8, id UInt64)",
             cast(typed_json, "JSON(max_dynamic_paths=8, id UInt64)"), settings=json_settings),
        Case("array_json", "Array(JSON)",
             "arrayMap(i -> CAST(concat('{\"id\":', toString(number + i), '}') AS JSON), range(number % 4))",
             settings=json_settings),
        Case("array_dynamic", "Array(Dynamic)",
             "arrayMap(i -> if(i % 2 = 0, CAST(number + i AS Dynamic), CAST(toString(number + i) AS Dynamic)), range(number % 4))"),
        Case("array_variant", f"Array({variant})",
             f"arrayMap(i -> if(i % 2 = 0, CAST(number + i AS {variant}), CAST(toString(number + i) AS {variant})), range(number % 4))",
             settings=", use_compact_variant_discriminators_serialization=0"),
    ]
    for name in ("Int8", "BFloat16", "Float32", "Float64"):
        typ = f"QBit({name}, 16)"
        value = f"arrayMap(i -> to{name}(toInt64(i) - 8 + toInt64(number % 5)), range(16))"
        result.append(Case(f"qbit_{name.lower()}", typ, cast(value, typ)))
    typ = "QBit(Int8, 16, 8)"
    result.append(Case("qbit_int8_stride", typ,
                       cast("arrayMap(i -> toInt8(toInt64(i) - 8 + toInt64(number % 5)), range(16))", typ)))
    typ = "QBit(Float32, 16)"
    qbit_value = cast("arrayMap(i -> toFloat32(i + number % 5), range(16))", typ)
    result.append(Case("nullable_qbit", f"Nullable({typ})",
                       f"if(number % 3 = 0, CAST(NULL AS Nullable({typ})), CAST({qbit_value} AS Nullable({typ})))"))
    result.append(Case("array_qbit", f"Array({typ})",
                       f"arrayMap(j -> CAST(arrayMap(i -> toFloat32(i + j + number % 5), range(16)) AS {typ}), range(number % 3))"))
    point = "tuple(toFloat64(number % 97) / 4, -toFloat64(number % 89) / 8)"
    points = f"arrayMap(i -> tuple(toFloat64(number % 97 + i), -toFloat64(i) / 2), range(number % 4))"
    result.append(Case("geo_point", "Point", cast(point, "Point")))
    for name in ("MultiPoint", "LineString", "Ring"):
        result.append(Case(f"geo_{name.lower()}", name, cast(points, name)))
    for name in ("MultiLineString", "Polygon"):
        value = f"arrayMap(j -> {points}, range(number % 3))"
        result.append(Case(f"geo_{name.lower()}", name, cast(value, name)))
    value = f"arrayMap(k -> arrayMap(j -> {points}, range(k % 3)), range(number % 3))"
    result.append(Case("geo_multipolygon", "MultiPolygon", cast(value, "MultiPolygon")))
    geometry = (f"if(number % 2 = 0, CAST(CAST({point} AS Point) AS Geometry), "
                f"CAST(CAST({points} AS LineString) AS Geometry))")
    result.append(Case("geo_geometry", "Geometry", geometry,
                       settings=", use_compact_variant_discriminators_serialization=0"))
    return tuple(result)


def aggregate_cases() -> tuple[Case, ...]:
    result = []
    for function in ("sum", "sumWithOverflow", "sumKahan", "avg", "min", "max",
                     "groupBitAnd", "groupBitOr", "groupBitXor"):
        arg_type = "Int32" if function in ("min", "max") else "UInt64"
        name = f"AggregateFunction({function}, {arg_type})"
        arg = cast("toInt64(number % 101) - 50" if arg_type == "Int32" else "number", arg_type)
        result.append(Case(f"aggregate_{function.lower()}", name, f"initializeAggregation('{function}State', {arg})"))
    # count() has no arguments and initializeAggregation requires at least one.
    count = ("multiIf(number % 3 = 0, (SELECT countState() FROM numbers(1)), "
             "number % 3 = 1, (SELECT countState() FROM numbers(2)), "
             "(SELECT countState() FROM numbers(3)))")
    result.append(Case("aggregate_count", "AggregateFunction(count)", count))
    result.append(Case("aggregate_count_uint64", "AggregateFunction(count, UInt64)",
                       "initializeAggregation('countState', number)"))
    nullable = cast("if(number % 3 = 0, NULL, number)", "Nullable(UInt64)")
    result.append(Case("aggregate_sum_nullable", "AggregateFunction(sum, Nullable(UInt64))",
                       f"initializeAggregation('sumState', {nullable})"))
    result.append(Case("array_aggregate_sum", "Array(AggregateFunction(sum, UInt64))",
                       "arrayMap(i -> initializeAggregation('sumState', toUInt64(number + i)), range(number % 4))"))

    for function, typ, expression in (
        ("any", "UInt64", "number"),
        ("anyLast", "UInt64", "number"),
        ("any_respect_nulls", "Nullable(UInt64)", nullable),
        ("anyLast_respect_nulls", "Nullable(UInt64)", nullable),
        ("min", "Int64", "toInt64(number % 101) - 50"),
        ("max", "String", "concat('s', toString(number))"),
        ("sum", "UInt64", "number"),
        ("sumWithOverflow", "UInt8", "toUInt8(number % 251)"),
        ("groupBitAnd", "UInt64", "number"),
        ("groupBitOr", "UInt64", "number"),
        ("groupBitXor", "UInt64", "number"),
        ("sumMap", "Map(Int32, Int64)", "map(toInt32(number % 3), toInt64(number % 101) - 50)"),
        ("minMap", "Map(Int32, Int64)", "map(toInt32(number % 3), toInt64(number % 101) - 50)"),
        ("maxMap", "Map(Int32, Int64)", "map(toInt32(number % 3), toInt64(number % 101) - 50)"),
        ("groupArrayArray", "Array(UInt64)", "arrayMap(i -> toUInt64(number + i), range(number % 4))"),
        ("groupArrayLastArray(3)", "Array(UInt64)", "arrayMap(i -> toUInt64(number + i), range(number % 4))"),
        ("groupUniqArrayArray", "Array(UInt64)", "arrayMap(i -> toUInt64(number + i), range(number % 4))"),
        ("groupUniqArrayArrayMap", "Map(Int32, Array(Int64))", "map(toInt32(number % 3), arrayMap(i -> toInt64(number + i), range(number % 4)))"),
        ("timeSeriesGroupArray", "Array(Tuple(UInt32, Float64))",
         "arrayMap(i -> tuple(toUInt32(number + i), toFloat64(i) / 2), range(number % 4))"),
    ):
        result.append(Case("simple_aggregate_" + function.lower().replace("(3)", "_3"),
                           f"SimpleAggregateFunction({function}, {typ})", expression))
    return tuple(result)


CASES = numeric_cases() + scalar_cases() + container_cases() + special_cases() + aggregate_cases()
