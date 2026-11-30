# Matches the x64 triplet in bastibe/libsndfile-binaries at a3e6f9769d.
set(VCPKG_TARGET_ARCHITECTURE x64)
set(VCPKG_CRT_LINKAGE dynamic)
set(VCPKG_LIBRARY_LINKAGE static)

if(PORT STREQUAL "libsndfile")
    set(VCPKG_LIBRARY_LINKAGE dynamic)
endif()
