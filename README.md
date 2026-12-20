# gom4z: the Graven Object Model for Zig

The Graven Object Model (GOM) is an opt-in run-time type system for Zig, with single inheritance and types that can be extended at run time. It depends only on Zig's standard library. Graven is its first user.

- **One type table.** Every type the system knows has an `Info` at its `TypeId`: primitives, enums, structs, unions, optionals, arrays, pointers and slices, typed references and classes. Size and alignment are recorded per type, never per instance.
- **Classes, single inheritance.** A class is a Zig struct (its *part*) and, optionally, the class it extends. An object is one block: each class's part from the root down, each laid out exactly as the compiler lays out its Zig struct, and no header. Objects carry no type: whoever holds one knows it (a typed sequence, a union's tag, or a fat reference `Ref(C)`: the address and the exact type).
- **Opt-in from Zig.** A struct joins by declaring `pub const _class = .{ .name = "Canvas", .extends = Space };`. Everything else stays plain Zig and pays nothing.
- **Run-time classes.** `defineClass` adds a class from a field list (an extension's, say), extending a Zig class or another run-time one.
- **References and walks.** `Ref(C)` is a typed reference; each type knows whether it holds references, so `walk` and `eachRef` skip what cannot.

The design, including what is planned (interfaces, extensions and scripting, the identity layer), is in [docs/design.md](docs/design.md).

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
