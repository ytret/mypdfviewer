set(revision "")
set(dirty false)
if(GIT_EXECUTABLE AND EXISTS "${SOURCE_DIR}/.git")
    execute_process(
        COMMAND "${GIT_EXECUTABLE}" -C "${SOURCE_DIR}" describe --tags --always
        RESULT_VARIABLE describe_result
        OUTPUT_VARIABLE revision
        OUTPUT_STRIP_TRAILING_WHITESPACE
        ERROR_QUIET
    )
    if(describe_result EQUAL 0)
        execute_process(
            COMMAND "${GIT_EXECUTABLE}" --no-optional-locks -C "${SOURCE_DIR}"
                status --porcelain --untracked-files=normal
            RESULT_VARIABLE status_result
            OUTPUT_VARIABLE changes
            ERROR_QUIET
        )
        if(status_result EQUAL 0 AND NOT changes STREQUAL "")
            set(dirty true)
        endif()
    else()
        set(revision "")
    endif()
endif()

# A Git tag can contain a double quote. Escape it for the C++ string literal.
string(REPLACE "\"" "\\\"" revision "${revision}")
# Preserve the header timestamp when the metadata is unchanged.
file(CONFIGURE OUTPUT "${OUTPUT_FILE}" CONTENT [=[
#pragma once

inline constexpr char gitRevision[] = "@revision@";
inline constexpr bool gitWorktreeDirty = @dirty@;
]=] @ONLY)
