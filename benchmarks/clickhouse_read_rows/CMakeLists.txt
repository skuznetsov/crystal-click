if (NOT TARGET dbms)
    message(FATAL_ERROR "clickhouse-read-rows must be added after ClickHouse declares the dbms target")
endif()

option(CLICKHOUSE_READ_ROWS_PROFILE "Instrument ClickHouse readRows operation scopes" OFF)

if (NOT TARGET clickhouse-read-rows)
    add_executable(clickhouse-read-rows "${CMAKE_CURRENT_LIST_DIR}/read_rows.cpp")
    target_sources(clickhouse-read-rows PRIVATE
        "${CMAKE_SOURCE_DIR}/src/Functions/registerFunctions.cpp"
        "${CMAKE_SOURCE_DIR}/src/Functions/intDiv.cpp"
        "${CMAKE_SOURCE_DIR}/src/Functions/divideImpl.cpp"
        "${CMAKE_SOURCE_DIR}/src/Functions/plus.cpp")
    if (EXISTS "${CMAKE_SOURCE_DIR}/src/Functions/FunctionBinaryArithmetic.cpp")
        target_sources(clickhouse-read-rows PRIVATE
            "${CMAKE_SOURCE_DIR}/src/Functions/FunctionBinaryArithmetic.cpp")
    endif()
    target_link_libraries(clickhouse-read-rows PRIVATE dbms clickhouse_aggregate_functions)
    execute_process(
        COMMAND git rev-parse HEAD
        WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
        OUTPUT_VARIABLE clickhouse_source_revision
        OUTPUT_STRIP_TRAILING_WHITESPACE
        ERROR_QUIET
        RESULT_VARIABLE clickhouse_revision_status)
    if (NOT clickhouse_revision_status EQUAL 0)
        set(clickhouse_source_revision "unknown")
    endif()
    target_compile_definitions(clickhouse-read-rows PRIVATE CLICKHOUSE_SOURCE_REVISION="${clickhouse_source_revision}")
endif()

if (CLICKHOUSE_READ_ROWS_PROFILE)
    target_compile_definitions(clickhouse-read-rows PRIVATE CLICKHOUSE_READ_ROWS_PROFILE=1)
    target_include_directories(clickhouse-read-rows PRIVATE "${CMAKE_CURRENT_LIST_DIR}")

    set(clickhouse_read_rows_profile_sources
        "${CMAKE_SOURCE_DIR}/src/IO/ReadBufferFromFileDescriptor.cpp"
        "${CMAKE_SOURCE_DIR}/src/IO/OpenedFile.cpp"
        "${CMAKE_SOURCE_DIR}/src/Compression/CompressedReadBufferBase.cpp"
        "${CMAKE_SOURCE_DIR}/src/Compression/CompressedReadBufferFromFile.cpp"
        "${CMAKE_SOURCE_DIR}/src/Compression/CompressionCodecLZ4.cpp"
        "${CMAKE_SOURCE_DIR}/src/DataTypes/Serializations/SerializationArray.cpp"
        "${CMAKE_SOURCE_DIR}/src/DataTypes/Serializations/SerializationTuple.cpp"
        "${CMAKE_SOURCE_DIR}/src/DataTypes/Serializations/SerializationNullable.cpp")

    foreach(profile_source IN LISTS clickhouse_read_rows_profile_sources)
        set_property(SOURCE "${profile_source}" TARGET_DIRECTORY dbms APPEND
            PROPERTY COMPILE_DEFINITIONS CLICKHOUSE_READ_ROWS_PROFILE=1)
        set_property(SOURCE "${profile_source}" TARGET_DIRECTORY dbms APPEND
            PROPERTY INCLUDE_DIRECTORIES "${CMAKE_CURRENT_LIST_DIR}")
    endforeach()
endif()
