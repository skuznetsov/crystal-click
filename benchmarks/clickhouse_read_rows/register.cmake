# CMAKE_PROJECT_ClickHouse_INCLUDE runs at project(). Wait until dbms exists.
function(crystalclick_register_read_rows)
    include("${CMAKE_CURRENT_FUNCTION_LIST_DIR}/CMakeLists.txt")
    set_target_properties(clickhouse-read-rows PROPERTIES
        RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/read_rows")
endfunction()

cmake_language(DEFER CALL crystalclick_register_read_rows)
