/* pear-msl: the Metal Shading Language compiler of pearOS as a program.  Source on stdin, LLVM bitcode in AIR form on stdout, diagnostics on stderr ("program_source:LINE:COL: error: ...").
 * Exit status: 0 a module (stderr holds the warnings), 1 the program does not compile, 2 wrong use.
 *   pear-msl [--std MAJOR.MINOR] [--no-fast-math] [-D NAME[=VALUE]]... < program.metal > program.air
 * The compiler itself is upstream/reef-msl (BSD-3-Clause, Reion Wong; upstream/PROVENANCE.md).  It is a process of its own, as MTLCompilerService is on a Mac: clang is large, a
 * source that crashes it takes nothing else with it, and pear-metal-helper (GPL-2.0) does not link LLVM (Apache-2.0).  pearOS code, BSD-2-Clause. */
#include "msl.h"

#include <llvm/Bitcode/BitcodeWriter.h>
#include <llvm/IR/LLVMContext.h>
#include <llvm/IR/Module.h>
#include <llvm/Support/raw_ostream.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include <iterator>
#include <unistd.h>

int main(int argc, char **argv)
{
    cutefish::reef::metal::MslOptions options;
    for (int i = 1; i < argc; i++) {
        const std::string a = argv[i];
        if (a == "--no-fast-math") {
            options.fastMath = false;
        } else if (a == "--std" && i + 1 < argc) {
            char *dot = nullptr;
            const long major = std::strtol(argv[++i], &dot, 10);
            const long minor = *dot == '.' ? std::strtol(dot + 1, nullptr, 10) : 0;
            options.languageVersion = int(major << 16 | minor);
        } else if (a == "-D" && i + 1 < argc) {
            const std::string d = argv[++i];
            const size_t e = d.find('=');
            options.macros.push_back({d.substr(0, e), e == std::string::npos ? "1" : d.substr(e + 1)});
        } else {
            std::fprintf(stderr, "usage: pear-msl [--std MAJOR.MINOR] [--no-fast-math] [-D NAME[=VALUE]]... < program.metal > program.air\n");
            return 2;
        }
    }
    const std::string source((std::istreambuf_iterator<char>(std::cin)), std::istreambuf_iterator<char>());
    llvm::LLVMContext context;
    std::string messages;
    std::unique_ptr<llvm::Module> module = cutefish::reef::metal::compileMsl(context, source, options, messages);
    std::fputs(messages.c_str(), stderr);
    if (!module)
        return 1;
    llvm::raw_fd_ostream out(STDOUT_FILENO, false);
    llvm::WriteBitcodeToFile(*module, out);
    out.flush();
    return out.has_error() ? 1 : 0;
}
