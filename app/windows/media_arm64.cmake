# media_kit_libs_windows_video 1.0.11 ships x64 binaries only. Keep the
# plugin's ANGLE headers, but link and install only native ARM64 libraries.
set(media_dir "${CMAKE_BINARY_DIR}/media-arm64")
file(MAKE_DIRECTORY "${media_dir}")
function(media_archive url hash)
  get_filename_component(name "${url}" NAME)
  file(DOWNLOAD "${url}" "${media_dir}/${name}" EXPECTED_HASH "SHA256=${hash}" TLS_VERIFY ON)
  file(ARCHIVE_EXTRACT INPUT "${media_dir}/${name}" DESTINATION "${media_dir}" PATTERNS ${ARGN})
endfunction()

media_archive(
  "https://github.com/media-kit/libmpv-win32-video-cmake/releases/download/20241021/mpv-dev-aarch64-20241021-git-0f78584.7z"
  d445d02ab2ee60b1b5988f08ce4d2394cdcc594e98321b746a313313e96133ae
  libmpv-2.dll libmpv.dll.a include/mpv)
# Electron distributes Chromium's ARM64 ANGLE DLLs.
media_archive(
  "https://github.com/electron/electron/releases/download/v35.7.5/electron-v35.7.5-win32-arm64.zip"
  0e0a58ecdb3baeb1c1ca372f809f304aab0988030eb5e0b9e4003d73677d7627
  libEGL.dll libGLESv2.dll LICENSE LICENSES.chromium.html)

# Electron does not ship import libraries. Import only the entry points
# referenced directly by media_kit_video; the rest use eglGetProcAddress.
function(angle_import name)
  string(JOIN "\n" exports ${ARGN})
  file(WRITE "${media_dir}/${name}.def" "LIBRARY ${name}.dll\nEXPORTS\n${exports}\n")
  execute_process(COMMAND "${CMAKE_AR}" /nologo /machine:arm64 "/def:${name}.def" "/out:${name}.lib"
    WORKING_DIRECTORY "${media_dir}" COMMAND_ERROR_IS_FATAL ANY)
endfunction()
angle_import(libEGL eglBindTexImage eglChooseConfig eglCreateContext eglCreatePbufferFromClientBuffer
  eglDestroyContext eglDestroySurface eglGetProcAddress eglInitialize eglMakeCurrent eglReleaseTexImage eglTerminate)
angle_import(libGLESv2 glBindTexture glFinish glGenTextures glTexParameteri)

if(TARGET media_kit_libs_windows_video_ANGLE_EXTRACT)
  add_dependencies(media_kit_video_plugin media_kit_libs_windows_video_ANGLE_EXTRACT)
endif()
target_include_directories(media_kit_video_plugin BEFORE PRIVATE "${media_dir}/include/mpv")
get_target_property(media_links media_kit_video_plugin LINK_LIBRARIES)
list(FILTER media_links EXCLUDE REGEX "/(ANGLE|libmpv)/")
set_property(TARGET media_kit_video_plugin PROPERTY LINK_LIBRARIES "${media_links}")
target_link_libraries(media_kit_video_plugin PRIVATE
  "${media_dir}/libmpv.dll.a" "${media_dir}/libEGL.lib" "${media_dir}/libGLESv2.lib")
list(FILTER PLUGIN_BUNDLED_LIBRARIES EXCLUDE REGEX "/(ANGLE|libmpv)/")
foreach(lib libmpv-2 libEGL libGLESv2)
  list(APPEND PLUGIN_BUNDLED_LIBRARIES "${media_dir}/${lib}.dll")
endforeach()
install(FILES "${media_dir}/LICENSE" "${media_dir}/LICENSES.chromium.html"
  DESTINATION "${CMAKE_INSTALL_PREFIX}/licenses/electron" COMPONENT Runtime)
