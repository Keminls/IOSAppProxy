//
//  fishhook_wrapper.m
//  上游 fishhook.c 是纯 C。Theos 的 _CFLAGS 是全局的，会把 -fobjc-arc
//  一并传给 .c 文件（clang 会报 unused-command-line-argument），
//  所以这里包一个 .m 来编译同一个源文件，上游代码保持原样不动。
//
//  上游：https://github.com/facebook/fishhook （BSD，见 fishhook/LICENSE）
//

#include "fishhook.c"
