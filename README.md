# gom4z: the Graven Object Model for Zig

The Graven Object Model (GOM) is an opt-in run-time type system for Zig, with single inheritance and types that can be extended at run time. It depends only on Zig's standard library. Graven is its first user.

- **One type table.** Every type the system knows has an `Info` at its `TypeId`: primitives, enums, structs, unions, optionals, arrays, pointers and slices, typed references and classes. Size and alignment are recorded per type, never per instance.
- **Classes, single inheritance.** A class is a Zig struct (its *part*) and, optionally, the class it extends. An object is one block: each class's part from the root down, each laid out exactly as the compiler lays out its Zig struct, and no header. Objects carry no type: whoever holds one knows it (a typed sequence, a union's tag, or a fat reference `Ref(C)`: the address and the exact type).
- **Opt-in from Zig.** A struct joins by declaring `pub const _class = .{ .name = "Canvas", .extends = Space };`. Everything else stays plain Zig and pays nothing.
- **One way to put types together.** A `Builder` records types step by step, the opposite of `@typeInfo` (enums, structs, packed structs, unions, tagged unions, classes extending Zig ones, interfaces), and `finalize` enters all of them or none; at compile time the same steps make a constant for a `Static` table. Underneath is plain data, a `TypeDef`.
- **References and walks.** `Ref(C)` is a typed reference; each type knows whether it holds references, so `walk` and `eachRef` skip what cannot.

The design, including what is planned (extensions and scripting), is in [docs/design.md](docs/design.md).

## Use

Zig 0.17.0. In your `build.zig.zon`, depend on a commit:

```zig
.gom4z = .{
    .url = "git+https://github.com/Mnemopyx/gom4z#<commit>",
    .hash = "<hash zig fetch prints>",
},
```

and in `build.zig`:

```zig
const gom = b.dependency("gom4z", .{ .target = target, .optimize = optimize });
mod.addImport("gom4z", gom.module("gom4z"));
```

Run the tests with `zig build test`.

## Licence

MIT, the same licence as Zig's runtime (Mnemopyx, 2026-12-19), so any Zig program can take it in on the same terms as `std`. See [LICENSE](LICENSE).

The history up to the move comes from Graven's `lib/core/typed` (Graven `ui-dev` 889d6b9 to 8dc133f), kept with `git filter-repo`.

## Example: a calculator calling std.math at run time

`examples/types/main.zig` puts together one of each kind of type with the builder, each in a test.

`examples/calc` is a REPL (`zig build calc`) that knows no function at compile time. `examples/calc/math.zig` is its whole Zig side: a namespace tagged `pub const _fns = .all;` holding one-liners over `std.math` (generic ones instantiated with `fns.at(std.math.sqrt, .{f64})`) and constants. `Functions.expose` reflects over it at compile time, puts each signature in the type table and generates a thunk per function with one uniform signature; the REPL looks names up at run time, converts its numbers to each parameter's type as the table says (a float, a whole number, a bool), and calls through the thunk. Errors a function returns come back as errors.

Functions typed at the prompt are functions too: `f(x) = x^2 + 1` makes a signature in the type table at run time and a thunk with a context, and Zig functions taking a function (`integrate(f: Fn(fn (f64) f64), a, b)`) are handed either kind, the signatures compared by hash. Methods (a class's functions, the receiver an object checked by class) and interfaces (types in the table, implemented by Zig classes and by classes made at run time, called through `Dyn(I)`) are in `src/fns.zig`.

```
> r = 3
> area = pi * r ^ 2
> sqrt(area / pi)
3
> fact(20)
2432902008176640000
> f(x) = x^2 + 1
> integrate(f, 0, 3)
12.000000000000012
> :fns
```
