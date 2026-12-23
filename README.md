# Kiki Lang: query, markup, coding

Kiki is a statically typed query, markup and programming language for interactive data apps.

It started as a search for a better query language, then grew markup and reactive UI features so a
plain-text file can be an interactive data tool.

This repo is the compiler, bytecode VM, reactive runtime, and CLI. It is what power
[kikiai.app](https://kikiai.app) IDE, where you can try the [live language
tour](https://kikiai.app/try/lang-tour) (runs locally in browser via WebAssembly), read the
[introductory post](https://kikiai.app/blog/introducing-kiki/), or browse more
[examples](https://kikiai.app/try).

## A Kiki program

```kiki
# Kiki Lang

Kiki is \(bold ~ literate): ordinary lines are prose, while lines starting with `> ` or inline \(12 + 34) are code.

## Functions and pattern matching

> fib = fn 0 -> 0
        fn 1 -> 1
        fn n -> fib (n - 1) + fib (n - 2)

It can be called as \(fib 10).

## Collections, static types, and inline tests

Here are list, record, and table (`_` is an empty cell):

> names = ["alice" "bob"]
> alice = {name = "alice" age = 20}
> users = |name  age  role  |
           alice 16   intern
           bob   30   eng
           cleo  22   _

Kiki is statically typed. `=>` is inline test:

> type-of names => :[string]
> type-of alice => :{name = string age = int}
> type-of users => :|name = string age = int role = string?|

## Queries

Queries are the most important part of the language. They are served by a columnar query engine:

> users
    |> filter age >= 18
    |> extend label = (role or-else "guest")
    |> sort -age

## Algebraic effects

Errors and nulls are handled with algebraic effects:

> 10 / 0  => !div-by-zero
> users.9 => !null

> safe-div = fn :int a :int b ->
    handle !div-by-zero -> 0
    a / b
> safe-div 10 0 => 0

Users can define custom effects:

> total = fn x -> x + !tax x
> handle !tax n -> resume (n * 0.08)
  total 100 => 108

## Reactive UI and plain-text apps

Session-scoped state creates interactive UI elements:

> min-age = state (18 |> slider 0 50 1)
> field "Min age" min-age
> users |> filter age >= min-age |> chart.bar

State variables are effects under the hood, so `handle` can run what-if analysis:

> handle !min-age -> resume 25
  users |> filter age >= min-age |> aggregate count => 1

Mutations rewrite the plain-text table directly:

> new-name = state ""
> row [(field "Name" new-name)
       (button "Add user" (table.insert users [{name = new-name age = 25 role = null}]))]
```

[Run this file in browser](https://kikiai.app/try/lang-tour) to try the live sliders, charts, and table mutations.

![The Reactive UI section of lang-tour.ki running live in Kiki](https://kikiai.app/blog-assets/lang-tour-live.png)

Kiki is built for in-memory working datasets and data tools, not analytical data warehouses.

## Architecture

**Queries and ordinary functions compile through one IR.** Relational verbs lower to logical query
plans embedded inside block-argument SSA. Before lowering plans to columnar kernels, the compiler
runs plan fusion, predicate pushdown, and column pruning, while inlining non-recursive helpers and
if-converting simple branches.

**Static types, untagged runtime.** Hindley-Milner inference with row polymorphism and algebraic
effects checks the whole document at compile time. VM registers hold untagged 64-bit words and
tables store flat typed columns. Static type witnesses are kept only where formatting, charts, or UI
views need them.

**One cooperative scheduler for reactive cells and imperative tasks.** Reactive document cells and
imperative tasks run as suspendable fibers on a single scheduler. A computation heavy cell will not
freeze the doc editing. When edited, bytecode-equality and value-equality cutoffs stop unnecessary
downstream recomputation.

**Lossless syntax tree with provenance.** Every byte of source belongs to a syntax node with
stable identities, like a CRDT. Queries also track cells back to their literal source tables, which
is what lets an editor turn a cell edit in a filtered view into a clean write-back to the plain-text
table.

## Build and CLI

Requires Zig `0.17.1`.

```sh
zig build -Doptimize=ReleaseFast
./zig-out/bin/kiki help
```

```sh
printf '> 1 + 2\n' | zig build run -- -                # evaluate and render text
zig build run -- page.ki --output html                 # evaluate and render html
zig build run -- run script.ki -- arg1 arg2            # execute `main` task
zig build run -- test test/query.ki                    # run `=>` tests
zig build run -- format page.ki                        # format in place
zig build run -- debug --stage source..output page.ki  # output internal IRs
zig build test                                         # run zig tests and kiki test
```

The language reference lives in [`doc/`](doc/) folder and can also be viewed in the
[app](https://kikiai.app/doc/index).

## License

MIT — see [LICENSE](LICENSE).
