#+build windows
package netplay

// Without this file the netplay doesn't link on Windows: "unresolved external symbol" for
// floor, qsort and the rest of the C standard library.
//
// Windows has two builds of that library, libcmt and msvcrt, and a program normally gets one
// by default. Odin's raylib package tells the linker not to use libcmt, and its curl package
// not to use msvcrt. The netplay uses both packages (curl through the server it runs), so it
// would get neither. Here we pick one ourselves, the same as apps/client/crt_windows.odin.
@(require, extra_linker_flags = "/NODEFAULTLIB:msvcrt.lib /NODEFAULTLIB:vcruntime.lib /NODEFAULTLIB:libucrt.lib")
foreign import crt {
	"system:libcmt.lib",
	"system:libvcruntime.lib",
	"system:ucrt.lib",
}
