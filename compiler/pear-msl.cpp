/* pear-msl: the Metal Shading Language compiler of pearOS as a program.  Source on stdin, LLVM bitcode in AIR form on stdout, diagnostics on stderr ("program_source:LINE:COL: error: ...").
 * Exit status: 0 a module (stderr holds the warnings), 1 the program does not compile, 2 wrong use.
 *   pear-msl [--std MAJOR.MINOR] [--no-fast-math] [--dynamic] [--link INSTALLNAME]... [-D NAME[=VALUE]]... < program.metal > program.air
 * The compiler itself is upstream/reef-msl (BSD-3-Clause, Reion Wong; PROVENANCE.md).  It is a process of its own, as MTLCompilerService is on a Mac: clang is large, a
 * source that crashes it takes nothing else with it, and pear-metal-helper (GPL-2.0) does not link LLVM (Apache-2.0).  pearOS code, BSD-2-Clause. */
#include "msl.h"

#include <llvm/Bitcode/BitcodeWriter.h>
#include <llvm/IR/Constants.h>
#include <llvm/IR/GlobalVariable.h>
#include <llvm/IR/LLVMContext.h>
#include <llvm/IR/Module.h>
#include <llvm/Support/raw_ostream.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include <iterator>
#include <string>
#include <vector>
#include <unistd.h>

namespace cutefish::reef::metal::msl {
extern bool mangledVisible;	// entry_points.cpp (Modified for pearOS)
}

/* The tables Apple's AIR linker writes into a module linked against dynamic libraries (what compile.rs reads as `air.dyld_flat_table`): the install names with their
 * offsets in one string table, and the module's imports, the declarations it calls that a dynamic library defines.  Which library defines which is decided when a
 * pipeline is made, so every declaration of a C++ mangled name ("_Z...") is listed. */
static void writeDyldTables(llvm::Module &m, const std::vector<std::string> &links)
{
    llvm::LLVMContext &c = m.getContext();
    std::vector<llvm::Constant *> imports;
    for (llvm::Function &f : m)
        if (f.isDeclaration() && !f.use_empty() && f.getName().starts_with("_Z"))
            imports.push_back(&f);
    std::string strings;
    std::vector<llvm::Constant *> libs;
    llvm::Type *i32 = llvm::Type::getInt32Ty(c);
    llvm::StructType *pair = llvm::StructType::get(c, {i32, i32});
    for (const std::string &name : links) {
        libs.push_back(llvm::ConstantStruct::get(pair, {llvm::ConstantInt::get(i32, strings.size()), llvm::ConstantInt::get(i32, name.size())}));
        strings += name;
        strings.push_back('\0');
    }
    auto global = [&](llvm::Type *t, llvm::Constant *init, const char *name) {
        auto *g = new llvm::GlobalVariable(m, t, false, llvm::GlobalValue::ExternalLinkage, init, name);
        g->setVisibility(llvm::GlobalValue::HiddenVisibility);
        g->setSection(name);
        return g;
    };
    auto *libType = llvm::ArrayType::get(pair, libs.size());
    auto *strType = llvm::ArrayType::get(llvm::Type::getInt8Ty(c), strings.size());
    auto *flatType = llvm::ArrayType::get(llvm::PointerType::get(c, 0), imports.size());
    llvm::GlobalVariable *a = global(libType, llvm::ConstantArray::get(libType, libs), "air.dyld_lib_table");
    llvm::GlobalVariable *b = global(strType, llvm::ConstantDataArray::getString(c, strings, false), "air.dyld_str_table");
    llvm::GlobalVariable *d = global(flatType, llvm::ConstantArray::get(flatType, imports), "air.dyld_flat_table");
    std::vector<llvm::Constant *> used = {a, b, d};
    auto *usedType = llvm::ArrayType::get(llvm::PointerType::get(c, 0), used.size());
    auto *u = new llvm::GlobalVariable(m, usedType, false, llvm::GlobalValue::AppendingLinkage, llvm::ConstantArray::get(usedType, used), "llvm.used");
    u->setSection("llvm.metadata");
}

int main(int argc, char **argv)
{
    cutefish::reef::metal::MslOptions options;
    std::vector<std::string> links;
    for (int i = 1; i < argc; i++) {
        const std::string a = argv[i];
        if (a == "--no-fast-math") {
            options.fastMath = false;
        } else if (a == "--dynamic") {
            cutefish::reef::metal::msl::mangledVisible = true;	// a dynamic library: its visible functions are exported under their mangled names
        } else if (a == "--link" && i + 1 < argc) {
            cutefish::reef::metal::msl::mangledVisible = true;	// linked against a dynamic library (MTLCompileOptions.libraries), named by install name
            links.push_back(argv[++i]);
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
            std::fprintf(stderr, "usage: pear-msl [--std MAJOR.MINOR] [--no-fast-math] [--dynamic] [--link INSTALLNAME]... [-D NAME[=VALUE]]... < program.metal > program.air\n");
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
    if (!links.empty())
        writeDyldTables(*module, links);
    llvm::raw_fd_ostream out(STDOUT_FILENO, false);
    llvm::WriteBitcodeToFile(*module, out);
    out.flush();
    return out.has_error() ? 1 : 0;
}
