#!/usr/bin/env python3
"""Splits the JNA interface of the generated Kotlin bindings.

uniffi 0.28 puts every function of the library in one interface. On a JVM, JNA implements it with a
proxy class whose initializer has a size limit (64 kB of bytecode): past some 2000 functions the
first call fails with MethodTooLargeException. Android has no such limit, the JVM tests do.
The interface becomes several, and `UniffiLib` a class that delegates to them.
    split-kotlin-lib.py <fondation_client_core.kt>
"""
import re
import sys

PART = 500


def main(path):
    with open(path, encoding="utf-8") as f:
        text = f.read()
    start = text.index("internal interface UniffiLib : Library {\n")
    end = text.index("\n}\n", start) + 3
    block = text[start:end]
    first = re.search(r"^    fun ", block, re.M)
    if not first:
        sys.exit("no function found in UniffiLib")
    head = block[block.index("\n") + 1 : first.start()]
    functions = re.split(r"^(?=    fun )", block[first.start() : -3], flags=re.M)
    functions = [f.rstrip() for f in functions if f.strip()]
    parts = [functions[i : i + PART] for i in range(0, len(functions), PART)]

    load = 'loadIndirect<UniffiLib>(componentName = "fondation_client_core")'
    if head.count(load) != 1:
        sys.exit("the loading of UniffiLib changed: update split-kotlin-lib.py")
    names = [f"UniffiLibPart{i}" for i in range(len(parts))]
    loads = ", ".join(load.replace("<UniffiLib>", f"<{n}>") for n in names)
    head = head.replace(load, f"UniffiLib({loads})")

    out = [f"internal interface {n} : Library {{\n" + "\n".join(p) + "\n}\n" for n, p in zip(names, parts)]
    params = ", ".join(f"p{i}: {n}" for i, n in enumerate(names))
    delegates = ", ".join(f"{n} by p{i}" for i, n in enumerate(names))
    out.append(f"internal class UniffiLib({params}) : {delegates} {{\n{head.rstrip()}\n}}\n")
    with open(path, "w", encoding="utf-8") as f:
        f.write(text[:start] + "\n".join(out) + text[end:])
    print(f"UniffiLib: {len(functions)} functions in {len(parts)} interfaces")


main(sys.argv[1])
