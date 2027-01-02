# Graven Object Model

Dec 19, 2026, updated Dec 21 · Mnemopyx

The Graven Object Model (GOM) is an opt-in run-time type system for Zig, with single inheritance, run-time extension and object-tree serialization. Its layout stays compatible with Zig’s own. It depends only on Zig’s standard library and is meant to become a library of its own; Graven is its first user.

## Purpose

Mnemopyx, 19 Dec: “A big motivating factor is runtime type extension for scripting and extensions loaded at runtime. Zig code should be able to call into extension code that meets its static typing requirements and extension code should be able to call out into Zig where permitted and compatible. A live scripting language should be able to inspect everything in the GOM.”

Mnemopyx, 20 Dec: “We’re literally building a compilation runtime around objects that are either the result of compilation or at least satisfy the appearance.” The type table is the debug info that lets a program load types it was not compiled with; scopes are the symbol table (objects have no names: “Their type information and address are bound to a name … It’s possible to find an object by looking it up: scope1.scope2...name”); references by number, and outside references between files of a set, are relocations and external symbols; formulas are code linked against the symbol table; reactivity is incremental recompilation.

**Objects carry no type (stage 0, decided 20 Dec).** Mnemopyx: “object instances should not contain their type. The parent scope has to know the type to hold the reference.” And: “It’s what allows statically compiled code and data to interoperate with dynamically compiled code and data.” An object is its parts and nothing else, laid out as its class says, with no header: exactly what compiled Zig would make. Its type is known to whoever holds it: a typed sequence (`Children(T)`, every item a `T`), a union's tag, or a reference. A reference to a class that may be extended (`Ref(C)`, `C` or any class extending it, including one an extension defines at run time) is a fat reference: the address and the exact type, as Zig's interface pointers or Rust's `dyn`. An `Obj` is that pair. What starts from an object (walks, the inspector, serialization, the reverse-reference index, reactivity) starts from typed roots and carries the type along. The debug escape checks keep each object's segment in a side table, not in the object.

Everything else in this document serves three goals:

1. **Zig calls into extensions.** Zig code states a static requirement, a class or an interface. It can then call any object whose class meets that requirement, including a class that an extension defined at run time, Wasm extensions among them.
2. **Extensions call out into Zig.** They can call only what they are permitted to call, and only where the types match.
3. **Scripts see everything.** A live scripting language can inspect every type, object and reference in the GOM.

[Extensions and scripting](#extensions-and-scripting-design) sets out how.

**Licence: MIT** (Mnemopyx, 19 Dec), the same licence as Zig’s runtime, so that any Zig program can take the GOM in on the same terms as `std`, with nothing more to comply with. While it lives in Graven (`lib/core/typed`), it is the one exception to the LGPL that covers the rest of Graven’s `lib/`. Its files carry `SPDX-License-Identifier: MIT`, and Graven’s `LICENSE` names the exception (ui-dev `8dc133f`).

## Features

The GOM gives Zig programs run-time type information without imposing anything on code that doesn’t use it (Mnemopyx, 19 Dec):

1. **A run-time type system.** Tagged Zig types enter a type table at compile time, and more types can be added at run time.
2. **The possibility of garbage collection.** Pointer maps, safepoints and roots make a collector possible; it stays optional.
3. **Single-inheritance polymorphism.** The base class’s part comes first, and each derived class’s part follows it contiguously in memory. Size is recorded per type, never per instance.
4. **Object-tree serialization and deserialization.** A whole tree is written and read using its type definitions. Each reference is written as the index of its target in the file, and the pointers are rebuilt on reading, so no stored IDs are needed.
5. **Memory layout compatible with Zig.** Each class’s part is exactly a Zig struct, and its fields are Zig structs, unions, enums and primitives as the compiler lays them out. Field offsets come from `@offsetOf`, so they always match.
6. **Entirely opt-in from Zig.** Only tagged types join. An untagged type, module or program pays nothing: no headers, no table entries, no generated code. A tagged type stays an ordinary Zig type everywhere else.
7. **Extensions and scripts as equals.** Classes and interface implementations from extensions loaded at run time, Wasm ones among them, can be called from Zig through the same tables as Zig’s own. Extensions call into Zig through typed, permitted imports, and a live scripting language can inspect the whole model.

Objects are essentially structs. The type system describes memory; it never owns it. Object data may live in `.data`, on the stack, or wherever an allocator puts it, including a collector.

## Terms

The terms are the standard object-oriented ones, chosen for correctness and not to fit any existing vocabulary (Mnemopyx, 19 Dec). They also match AssemblyScript.

| Term | Meaning |
| --- | --- |
| type | anything described in the type table |
| class | a type that can be extended and has a run-time type ID; a Zig struct opts in with `pub const _class = .{ … }` |
| object (instance) | a value of a class, its type known to whoever holds it (it carries none itself); “object” is the usual noun |
| extends | a class’s single parent: its **base class**; the class is a **derived class** of it |
| part | a class’s own fields, laid out after its base class’s part |
| interface | a named set of operations |
| implements | a class declares, in its `_class` tag, the interfaces it provides |

Conformance is **nominal** (Mnemopyx: “Zig is a nominal sort of language. We aim to reduce unclear behaviors.”). A class implements an interface only by declaring it, never by happening to match its operations.

## Type information

A `Registry` (the type table) holds one `Info` per `TypeId`; a `TypeId` is an index into it. Every `Info` records:

- its name, and its scope (a namespace or class, or the root);
- its size and alignment, per type;
- `holds_refs`, whether a value of it can hold a reference directly or inside it. This serves as the pointer map: walks skip anything that can’t.
- its type, a \`Type\`: one of the cases below (Mnemopyx, 19 Dec: “We’re building an object system”, so type, never kind; gom4z c559790).

| Type | Holds |
| --- | --- |
| void, bool | nothing more |
| int | signedness, bits |
| float | bits |
| enum | tag type, names and values |
| struct | fields; layout (auto, extern, packed); a packed struct’s backing integer |
| union | tag type (none: untagged), layout, fields, and comptime-made functions reaching the active field |
| optional | child type, and a function reaching the payload |
| array | child type, length |
| pointer | child type, size (one, many, slice), const |
| ref | the class a typed reference (`Ref(C)`) points to: `C` or a class derived from it; none: any |
| class | base class, depth, its part’s struct type, the part’s offset |
| namespace | nothing: a scope for names (an extension’s) |
| opaque | size only (a function pointer, an opaque type) |
| signature | a function's type: parameter types, result type, whether it may fail (see Functions) |
| function | a function as a value (`Fn(F)`): a thunk and its context, of the signature named |

**Fields** record a name, a type, an offset (from `@offsetOf`), an explicit alignment, a default value, its lowest bit (in a packed struct) and notes. Notes record what the type alone can’t say: `unsaved` (never saved, rebuilt on reading; a raw pointer or a function is noted so without a tag, since a file can hold neither: Mnemopyx, 2026-12-26), `id_of` (a stable ID naming an object of some class; the identity layer's, under References), `index_of` (an int naming a place in a list of values) and `was` (the name the field had in older files).

## Putting types together: `TypeDef` (built 2026-12-28)

Mnemopyx, 28 Dec: “formalize the type definition API such that it may be used to create both constant and runtime type information”; then: “The comptime reflection API pulls types apart. We need a single API to put types together. Starting at the lowest level of primitive types. Then enum, struct, packed struct, union, tagged union. Then expanding into new areas: inheritance, interface.”

A `TypeDef` is plain data, and the only way a type gets into a table. It is the opposite of `@typeInfo`, with its names, each layer made of the ones above it here:

| Layer | Given | Worked out |
| --- | --- | --- |
| void, bool, int, float | bits, signedness | size, alignment |
| pointer (one, slice, many), optional, array, ref | the type they hold | layout, how null is stored |
| enum | names; optionally values, tag type | 0, 1, …; the smallest unsigned tag that holds them |
| struct | fields; optionally offsets, alignments, defaults | offsets (each after the one before), size |
| packed struct | fields; optionally the backing integer | each field’s lowest bit, the backing integer |
| union | fields | layout, with the hidden tag Zig gives one in safe builds |
| tagged union | the same, with an enum or `.auto` | the tag; where tag and payload lie |
| class (inheritance) | parent, own fields, methods (`methods.newMethod`), the interfaces it implements | its part’s place, ancestors, a table of functions for each interface |
| interface | named functions with their types; optionally a scope | their signatures, the object left out |

- **The names are Zig’s** (Mnemopyx, 28 Dec: “Yes, make it match.”): what `std.builtin.Type` has a word for has it in the table, in a `TypeDef`, in the builder and in `reflect` alike: `tag_type`, `field_names`, `field_values`, `backing_integer`, `param_types`, `return_type`, `default_value_ptr`, `@"align"`, `attrs.@"const"`, `.@"fn"`. The rest is gom4z’s own (`notes`, `parent`, `offset` …). Fields stay one list of `Field`, not Zig’s lists side by side.
- **Where one comes from.** `TypeDef.of(T)` is Zig type `T`’s, a constant. Any other is written out in source, or filled in by an extension, a script or a file’s type table while the program runs.
- **Naming other types** (`TypeDef.Use`): `.of(T)`, `.{ .def = &other }`, `.{ .id = t }`, one the table has, or `.{ .in = i }`, one defined together with it (a builder’s). Definitions may name each other in a circle; one that holds itself by value is refused.
- **Where it goes.** `Static(.{ Space, &bin })` puts it in a constant table (`S.id(&bin)`); `r.define(al, &bin)` in a registry, `r.defineAll` several at once. One reader, `Intern`, does both by the same rules. What `define` is given may go when it returns; refused, it leaves the table as it was.
- **Refusals** (`error.BadDefinition`, `MissingFunction`, `SignatureMismatch`, `Duplicate`, `NotAClass`, `NoSuchType`, `TooLarge`) are compile errors for a constant table. A layout given may be larger than the fields need, never smaller.
- **Checked against Zig:** a test puts each layer together by hand and compares it with the Zig type of the same shape. (Zig is free to reorder an ordinary struct’s fields; a definition keeps them in order, as `extern` does.)
- **Not yet:** vectors, error unions. A walk or `fieldOf` gives a packed struct’s field as the byte it begins in, not as a value of its own; saving, reading and copying go by its bits (`Registry.Loose`, 28 Dec).

### The builder (`src/builder.zig`)

Mnemopyx, 28 Dec: “Builder interface. Each type built and finalized in transactional style.” And, of `try` on each step: “What’s going to fail there?” So only the end can fail. “fn start with verbs. addField() is clearer than field().”

```zig
var b: gom.Builder = .init(al);
defer b.deinit();
const fit = b.addEnum("Fit");
fit.addField(.{ .name = "loose" });
fit.addField(.{ .name = "tight" });
const gear = b.addClass("Gear", .of(Part));
gear.addField(gom.newField(u32, .{ .name = "teeth", .default = 12, .was = "count" }));
gear.addField(gom.newField(fit.type, .{ .name = "fit" }));
gear.addField(gom.newField(b.addRef(gear.type), .{ .name = "next" }));
try b.finalize(&r);
const t = b.getId(gear);
```

- **Steps record** `TypeDef`s that name each other by place. The first problem, memory running out among them, is kept; `finalize` returns it, and `b.problem` names the type and field.
- **A field is made on its own** (Mnemopyx: “Maybe addField() takes a builder as a param that returns a fieldInfo”, then “I could see newField taking a series of name=value”, “Including the initial name”): `newField(type, options)`. The options (`FieldOptions(T)`) are `name`, which must be given, `default`, `offset`, `@"align"`, and the notes by their names in a Zig class’s `_fields`: `unsaved`, `id_of`, `index_of`, `was`. Given a Zig type, the default is a value of it, checked by the compiler; a type known only by its ID or definition takes a pointer to one.
- **What a type is, is set on its handle:** `setLayout(.@"packed")` and `setBackingInteger` on a struct, `setTagType(.auto)` or `setTagType(.{ .type = fit.type })` on a union, `setTagType(u8)` on an enum. The names are Zig’s own.
- **An interface** is made the same way: `const shape = b.addInterface("Shape"); shape.addFn(newFn(.{ .name = "scale", .param_types = .{f64}, .return_type = f64 }));` (Mnemopyx: “newFunction becomes newFn. That’s how Zig refers to them in the reflection API.”). A class has it by `disc.addInterface(shape, .{ .scale = scaleBy })`.
- **Examples** of each kind of type, compiled and run by `zig build test`: [examples/types/main.zig](../examples/types/main.zig).
- **All or nothing.** One builder’s types are checked, laid out and entered together, so they may refer to each other. Refused or abandoned, they leave the table as it was; entered, they cannot change.
- **At compile time** the same steps (`var b: Builder = .{};`) end in `b.makeGroup()`, a constant a `Static` table lists; `S.id(parts.get("Gear"))` is a type’s ID. A problem is a compile error: “Loop.me refused: BadDefinition”.

## Layout: run-time sizeOf, checked against Zig

Mnemopyx, 19 Dec: “With Zig `@sizeOf` a builtin, we can have a runtime `sizeOf()` and compare the two for native Zig types.” Built in gom4z 6066bb2.

- **The rules** (`src/layout.zig`). A type’s size and alignment are worked out from what it is made of, the way the Zig compiler lays it out. This covers integers, floats, enums, arrays (sentinels included), pointers and slices, optionals (a pointer or slice uses the null address; anything else gets a flag byte), structs from their field offsets, packed structs and unions (as the integer of their bits), unions (a tag, or in safe builds the hidden one of an untagged union, goes before the payload when it is at least as aligned, after it otherwise), and classes (each part at its own alignment, no header); a reference is an address and a type ID. Only the target’s constants come from the compiler: pointer size, the alignment of 64-bit and wider integers and floats, and the sizes of `f80` and `f128`.
- **At compile time.** Every native type the registry takes in passes `layout.check(T)`, which refuses to compile if the rules and `@sizeOf` / `@alignOf` disagree. A new target or a new Zig therefore shows up as a compile error, not as wrong offsets at run time. The checks pass on x86-64, aarch64, 32-bit x86 (where `u64` and `f64` align to 4), 32-bit ARM, RISC-V, PowerPC, Windows and wasm32.
- **At run time.** `Registry.sizeOf(t)`, `alignOf(t)` and `offsetOf(t, name)` work these out from the type table alone. `offsetOf` on a class counts from the object’s start, including its part’s offset. Types defined at run time have nothing else to go on. Debug builds compare each Zig type and class with `@sizeOf`, `@alignOf` and `layoutOf(C)` as it is taken in, and panic on any difference. `checkLayouts()` compares the whole table and counts the differences. The tests compare `sizeOf`, `alignOf` and `offsetOf` with the builtins for every kind of type.
- **Where the rules can’t say,** the size the type was given is kept: opaque types.

## Objects and memory

An object is one block: one part per class from the root class down, and no header (stage 0, 20 Dec: the object carries no type; whoever holds it does). Each part starts at its base class’s end, aligned to the part’s own alignment.

| Offset | Holds | Recorded where |
| --- | --- | --- |
| 0 | the root class’s fields | the root class’s type info |
| each class’s part offset | that class’s own fields | that class’s type info |
| end | padding to the class’s alignment | the class’s size |

**Objects are structs.** `layoutOf(C)` works out a class’s instance layout at compile time, by the same rule the registry uses.

- `Instance(C)` holds an object as a plain Zig value: in static memory, on the stack, or inside another struct. Its parts are reached at compile-time offsets with no lookup, `obj(r)` gives it as an object (address and type) and, in debug builds, `bind` enters it in the live objects with its segment.
- `create` and `destroy` put an object wherever an allocator says (an arena, a pool, a collector), taking size and alignment from its class.
- `part` and `partAs(T, obj)` give a class’s part, or a base class’s, as bytes or as a `*T`. Plain Zig code can use that `*T` without knowing the GOM exists.
- **Limit:** Zig lays a part out itself, so an object’s bytes can’t be fixed at compile time. A static object is zeroed at start and its parts are set at run time. A class whose parts are all `extern struct` could be built fully at compile time, as a constant in `.data` (not built).

## Defining classes

**From Zig, at compile time.** A struct becomes a class by declaring a tag; both fields of the tag are optional:

```zig
pub const WorkArea = struct {
    pub const _class = .{ .name = "WorkArea", .extends = Canvas };
    pub const _fields = .{ .cache = .unsaved };
    margin: u8 = 0,
    cache: u32 = 0,
    home: Ref(Space) = .{},
    shown_in: Ref(Space) = .{},
};
```

- `class(T)` describes the struct and every type it is made of, at compile time. Repeated types are described once.
- The `_fields` declaration adds field notes. Both tags begin with an underscore to mark them as the object system’s own, so they never clash with a struct’s own `class` or `fields` (Mnemopyx, 19 Dec).
- **Build failures:** a base class that isn’t tagged, or an unknown note, fails the build. Planned: a reference to an untagged class, or a cycle in `extends`.
- **Static type table** (built; a constant since 2026-12-28): `const S = Static(.{ Frame, Sketch, … })` lists a program’s tagged classes; it adds every class they extend, base classes first, and gives each a `TypeId` fixed at compile time (0, 1, … in `S.types` order). `StaticWith(classes, more)` adds other Zig types after them (a document’s struct, the values a program saves), each with every type it is made of. The table (`S.table`, a `Table`) is made at compile time and read in place: every `Info`, and what finds one by Zig type, by scope and name, and a method by class and operation. Mnemopyx, 28 Dec: “The code generated at comptime should be used to generate data queried at runtime. Then the comptime code becomes unreferenced and discarded.” `S.registry()` is a registry of it with nothing to make; `S.register(&r)` gives it to an empty one. Types defined later, at run time or from Zig, are kept in the registry (`added`) and get the IDs after the table’s. `S.id(T)` and `S.find(T)` (any type in the table, null for one that is not) are compile-time constants. `S.partAs(&r, T, obj)` reaches a part at its compile-time offset after one `isA` (a walk up the chain by index), with no hashing; it works the same on run-time classes extending a static one. `S.create(&r, al, T)` makes one. `Registry.partAs` (no static table) still does one hash lookup.
- **How a type is taken in.** A Zig type’s definition is a constant (`TypeDef.of`); `Intern` turns definitions into table entries. It runs at compile time for a static table, and the definitions are then not in the program; `Registry.zigType` runs the same code for a type the table lacks, and the program then carries that type’s definition and those of everything it is made of. So name what a program describes in its `StaticWith`. Whether a type can hold a reference is marked once all of a group are in, so a type that contains itself (a node with a list of nodes) is marked rightly.

**At run time.** `Registry.define` adds a class (an extension’s) from a `TypeDef`. It can derive from a Zig class or from another run-time class. A run-time class is listed, walked and saved the same way as a Zig class.

**Scoped names.** Classes and namespaces are named within a scope:

- An extension’s classes go in its own namespace, so two extensions can each have a `Bin`.
- `lookup(scope, name)` searches one scope. `resolve` searches outward from the innermost scope, like a compiler’s scope chain.
- `qualifiedName` gives the full path, such as `gridfinity.Bin`.

## Extending types

Base and primitive types may be extensible at compile time, before their layout is fixed. A type that is already compiled can’t be extended in place, because its size is fixed and compiled code depends on it (Mnemopyx, 19 Dec).

- **At run time, only classes are open.** A run-time extension can add a derived class, whose part goes after its base class’s. It can’t change an existing type or part. `define` refuses a base that isn’t a class.
- **At compile time, base value types can be extended too (design, not built):**
  - *Extension points:* a base type the program owns (a point, a length, a colour, an ID) is declared as one, either as a field list or as a primitive.
  - *Extensions:* modules built into the same program add fields to it, each in its own module.
  - *Assembly:* a comptime pass gathers the base and every extension and builds the final Zig type once, before anything lays it out. Every user of the type sees that one layout.
  - *Primitives:* a primitive that gains fields changes from a primitive to a class (Mnemopyx: “literally changing the type from a primitive to a class, while maintaining the ability to access the data as a primitive value”). Its root part holds the primitive as its first field, so code that used it as a primitive keeps working.
  - *Provenance:* the type table records which module each field came from. Saving by field name keeps files readable by builds that lack an extension.
  - *Cost:* everything that uses an extended type is recompiled, and the build must know its extension modules.
- **A class’s own part follows the same rule.** It can grow at compile time, which recompiles its dependents, but never in place at run time. Adding a derived class at the end of a chain is always possible.
- **To get more from a sealed value type:** compose it (a struct or part that holds it beside new fields), or make a distinct type over it with the same size, such as a length that is an `f64` in mm.

## References

**The base model is pointers** (Mnemopyx, 19 Dec: “object-id should not inherently be a part of the base GOM, but a layer atop it”). The base model has no object IDs. Its parts are the type table, pointer maps, and references that are direct pointers.

- Objects refer to each other by typed reference, `Ref(C)`: a direct pointer to an object of class `C` or of a class derived from it.
- The type table knows every reference field, so pointers can do everything in memory that IDs do. Following a link is a load. Finding an object’s users goes through the reverse index. Moving an object rewrites the pointers to it at a safepoint.
- Serialization writes each reference as the index of its target in the file, and reading rebuilds the pointers. An object needs no stored name to be saved and loaded.
- **Built (gom4z 951742c, `src/serial.zig`):** `serial.write(&r, al, roots, w)` writes the objects reachable from `roots` through `Ref`s, each once, breadth-first, as JSON: each object is its class’s qualified name and its parts by class name, each part its fields by name. Fields noted `unsaved` are left out. Values are written as follows: numbers (every integer width up to 128 bits), bools, enums by name, structs as objects, arrays and slices as lists (`u8` slices as strings), optionals, and tagged unions as `{ field: value }`. Single and many-item pointers and untagged unions are not written. `serial.read(&r, al, data, text)` makes every object first, then fills the fields, so references may point anywhere, cycles included. Slices go into the `data` allocator. Reading matches parts and fields by name: a field the file lacks keeps its class’s default, and one the class lacks is skipped. With this, `create` now starts each part at its class’s defaults when every field has one, else zeroed.
- **Binary (Mnemopyx, 2026-12-20: "Binary, little-endian with conversion for big-endian hosts"; `src/binary.zig`).** `serial.write` and `serial.writeWith` write binary; JSON stays as the readable form (`serial.writeJson`, and `binary.dump`, which turns a binary file into JSON by its own descriptors, with no type table). `serial.read` reads either. The file's type table names every type once; values carry no names: fields in their descriptor's order, integers at their width in bytes, floats as their IEEE bits (NaN, infinities and -0 exact), bytes as a count and the bytes, references as an index plus one, lists as a count and items, tagged unions as a field index and its value. Every number is little-endian on every host. Reading walks each value by the file's descriptor and puts it where the reader's type has it (classes, fields and union fields by name or `.was` (`_class = .{ .was = "Panel" }` for a class), a struct's own fields from beside it where they stood in its owner before (`_fields .content = .{ .beside = true }`), enum values by name, widths converted, values turned optional or not, lists and slices interchanged); a struct whose shape hash differs gets its `_upgrade` with the old value as JSON (`serial.Old`). A `_saved(self) T` hook gives what of a value is written (a cache left out). Tested on aarch64_be under QEMU. Several files may share one type table (`WriteOptions.types`, a `binary.TypeTable` written once with `TypeTable.write`, read with `binary.readTypes` and given as `ReadOptions.types`): an archive's entries then hold only their values. Serialization follows saved fields only (`eachSavedRef`), and a part is read from real values even where its data field defaults to `undefined`. Not yet: fields a newer writer added are dropped on reading, not kept and written back.

### Identity: a layer on top

Some things must name an object beyond its address, or beyond the run in which it lives. **Identity** is an optional layer for them, built on the base model and never required by it. Modern runtimes work the same way: the JVM, .NET and V8 hold direct pointers in their heaps, and give code outside stable handles (JNI global references, `GCHandle`, V8’s `Persistent`).

- **What it holds:** a table between objects and stable IDs (128 random bits, made once and never reused), with a lookup each way. The table sits beside the objects and is not in them. Objects stay exactly as in the base model, and an object without an ID costs nothing.
- **Who gets an ID:** only an object that something outside the pointer graph has to name. The ID is given when that first happens, or declared for a class when every object of it will need one.
- **Its users:**
  - the action log and undo: a deleted object that comes back has a new address, so recorded actions name it by ID;
  - Wasm extensions, scripts and RPC/MCP clients: they can’t hold host pointers. Handles that last one session can be plain handle-table slots, and anything that must last longer is an ID;
  - outside references: links between files, exported output traced back to its source, merging and collaboration;
  - work on other threads that must find an object again after a safepoint.
- **Moves:** the table holds pointers, so it is rewritten with everything else at a safepoint, and IDs never change.
- **Saving:** a file written with this layer records the ID of each object that has one, beside the references by index. A file without IDs is still a complete object tree.
- **Fields that hold an ID:** a class may store an ID as a value, noted `id_of = C`. This belongs to the identity layer. A reference inside the graph should be a `Ref(C)`.
- **Built (gom4z d3dad37, `src/identity.zig`):** `Id` is an `enum(u128)` (`.none` = 0) with `generate(io)`, `hex` and `parse`, the same as Graven’s `core.Id`. An `Identity` table keeps two maps, object to ID and ID to object. Its operations: `assign` (an ID an action recorded, or one read from a file; a clash is refused with `IdTaken` or `HasId`), `give` (a new ID from `io` if the object has none), `idOf`, `find`, `forget` and `moved(old, new)` for a safepoint. A class tagged `_class = .{ .identified = true }`, and every class extending it, gets an ID in `Identity.create`, and `Identity.destroy` forgets it. `eachIdRef` resolves a part’s `id_of` fields through the table. Given a table, `serial.writeWith` and `serial.readWith` save each object’s ID with it and restore it. The base model is unchanged: objects hold no ID, and an object without one costs nothing.

**Pointer maps.** Each type’s `holds_refs` flag and field table tell a walk where references can be. `eachRef(obj)` visits every object that `obj` refers to, inside slices, arrays, optionals and tagged unions too. On that, a program can:

- **Move objects:** compaction or a layout change rewrites every reference to a moved object, as a compacting collector does.
- **Answer “what uses this?”:** through a reverse index (object to referrers). Built in gom4z 4f47da4 (`src/uses.zig`), kept up to date at safepoints (decided by building it): `Uses.rebuild(objects)`, or `update(obj)` for each object whose references changed since the last safepoint. `usersOf(obj)` lists each slot referring to `obj`, with the object holding it, inside slices too. `retarget(old, new)` rewrites every such slot, so an object can move or be replaced. `remove(obj)` forgets what a departing object refers to. `check(objects)` counts the differences between the index and the objects (a debug check at a safepoint). The slots come from `Registry.eachRefSlot`. `Ref(C)` became a typed handle: `Ref(C).to(&r, obj)` is null unless `obj` is a `C`, `ref.get(&r)` returns the `C` part, and `S.deref(&r, ref)` returns it at a compile-time offset.
- **Save:** write each reference as the index of its target in the file, and rebuild the pointers on reading.
- **Check containment:** catch cycles, such as a container that contains itself.

**Collection is optional.** The default is that ownership follows containment: an object lives as long as its container holds it, and references are tracked, not counted. A collector stays possible because pointer maps, safepoints and type information are what one needs. It manages only what it allocated, and treats references into other memory as roots or as outside its heap.

## Safepoints, inspection and escape checks

**Safepoints.** Mnemopyx: “Inspecting the entire Graven object system should be possible at safepoints.” A safepoint is a moment when no change is under way, so every object is whole, every reference resolves and every index is current. In a program that changes its objects only through actions on one thread, there is one after every action, between frames, at each undo or redo step, and around saving and opening. Rules:

- Objects move only at a safepoint.
- Work on other threads never holds object pointers across a safepoint. It either holds IDs from the identity layer or reads a snapshot taken at the safepoint.

**Inspection.** `walk(obj)` visits every field of every part, root class first, by name and type. It goes depth-first through structs, arrays, slices, optionals and the active field of a tagged union, and it shows references without following them. `format` writes a primitive, enum, reference or string by name. One walk from the roots serves an inspector, a verifier, a whole-graph dump, and queries from extensions or clients.

**Debug escape checks.** Zig doesn’t catch a pointer to a local that outlives its frame, at compile time or at run time. The GOM catches that for its own references (Mnemopyx: “The ability to do some runtime escape checking for debug.”):

- In builds with runtime safety, the registry keeps the live objects with each one’s segment, a Segment (static, stack, heap, or gone; `Registry.segmentOf(obj)`; Mnemopyx, 19 Dec: segment, not storage), in a side table, not in the object. Release builds keep no table and run no checks.
- **At a safepoint:** `verify()` flags any reference from a longer-lived object to a stack object, and from a stack object to one in a younger frame.
- **As a scope ends:** releasing a stack `Instance` (in a `defer`), or destroying an allocated object, flags every live object still referring to it, at the moment it goes.
- **Limits:** only the GOM’s own references are checked, not raw pointers. The younger-frame test assumes the stack grows downward, so it is a heuristic.

## Interfaces (built 2026-12-28)

*Methods on classes follow [Methods and dispatch](#methods-and-dispatch-built-2026-12-21). Interfaces are for what unrelated classes have in common (transforms, for example).*

An interface is a type in the table: named functions, each with its signature, the object it is called on left out. In Zig it is a struct tagged `pub const _interface = .{};` declaring `fn (Obj, …)` types; at run time, `Builder.addInterface`. A class says which it implements: `pub const _class = .{ .extends = Canvas, .implements = .{ Drawable } };`, or `addInterface` on its handle. Conformance is nominal: matching names never make a class implement an interface.

- **Checked once,** when the class enters the table: every function must be there (`MissingFunction`) with the interface’s signature (`SignatureMismatch`). For Zig classes both are compile errors. A call checks nothing.
- **Inherited.** A class has the interfaces of the class it extends. It replaces functions by saying it implements the interface again; those it leaves out stay its parent’s.
- **Queries:** `isA(t, C)` and `implements(t, I)`.
- **Calls:** `Dyn(I).of(&r, obj)` is null or an object with its functions, called as `d.call(.area, .{})`. An interface Zig doesn’t know is called by name: `fns.callInterface`. A class of the program’s own and one made at run time are called alike.
- **First use:** the filters of [links between scopes](#links-between-scopes-built-2026-12-26), with a second interface, `Statistics`, for those that count.
- **Users:** systems that act on objects, such as a program’s commands, are users of the GOM, not part of it. Graven’s actions, for example, apply to whatever selection fits the classes and interfaces they declare.

## Extensions and scripting (design)

This is design only; none of it is built. It serves the [purpose](#purpose) above. Three things carry it: signatures in the type table, dispatch tables that work the same whatever implements them, and imports checked twice, for permission and for type.

**Signatures in the type table.** The table gains two new cases of Type:

- `function`: parameter types, a result type and an error set, each as a `TypeId`. Errors cross a boundary as values, never as traps or unwinding.
- `interface`: an ordered list of named operations, each with a signature.

*Revised 21 Dec:* a class's own overridable operations are no longer vtable slots in the class. They are generic functions, each keeping its own table keyed by class ([Methods and dispatch](#methods-and-dispatch-built-2026-12-21)). The interface tables below stay for interfaces. Every type also gets a **type hash** over its name, scope, field table and signatures. Two sides that name the same type compare hashes to know they agree on its layout.

**Zig calls into extensions: vtables and interface tables.**

- Each class has one **vtable**, its virtual slots in order. Each pair of a class and an interface it implements has one **interface table** (itable), that interface’s operations in order. For Zig classes the tables are built at compile time. For run-time classes they are built when the class is defined, and a missing operation or a signature that doesn’t match refuses the definition.
- Zig asks for a static requirement and gets a typed handle. `Dyn(I)` is a pair of `{ object, *const ITable(I) }`, where `ITable(I)` is an `extern struct` of function pointers generated at compile time from the interface’s Zig declaration. Calls through it are ordinary typed Zig calls. A requirement on a class works the same way, through `isA` plus the vtable.
- Getting a handle checks nominal conformance once: the class extends C, or declares `implements I`. After that a call is one indirect call, with no lookup by name.
- **Native implementations** fill the table with their own functions. **Wasm implementations** fill it with host trampolines, one per operation, generated from the signature. A trampoline turns the arguments into Wasm values (objects as handles, below), calls the instance’s export, and turns the result and error back. The caller cannot tell the two apart.
- The trampoline is built when the extension’s class is defined, from the export’s declared signature. A signature that doesn’t match refuses the definition then, never at call time.

**Objects across the Wasm boundary.** Wasm cannot hold host pointers.

- An object passes into Wasm as a **handle**: an `i32` slot in that instance’s handle table, carrying a generation so that a stale handle is caught. The table is a root for the collector, if there is one.
- Fields are reached through generated imports per class (`get`/`set` per field, or a bulk copy of a part). These imports are checked like any other import (below).
- An extension class’s parts live in host memory, laid out by its field table like any other class. Zig, scripts, the serializer and the inspector therefore see them the same way as Zig’s own objects. Only Wasm reaches them through handles.
- Field types in an extension class’s parts are limited to types with a fixed, pointer-free layout on both sides: integers up to 64 bits, floats, bools, enums, `Ref(C)` (a handle on the Wasm side), and structs, unions and arrays of these. Zig classes can extend an extension’s class only at compile time, against a published definition whose type hash matches.

**Extensions call out into Zig: permitted and type-compatible.**

- Zig publishes callable functions and class operations as **exports**, grouped into named **scopes**. Each export has a signature in the type table.
- An extension declares each import with the signature it expects. At instantiation the loader checks every import twice:
  1. **Permission:** is its scope granted to this extension? This is the WASI-style capability model: a scope is linked or it isn’t, and only granted imports are registered with the runtime.
  2. **Compatibility:** does its signature’s type hash equal the export’s?
- Either failure refuses instantiation, naming the import. A refused import is never left as a stub that traps when called.
- Calls back into the extension from inside an export are allowed to a bounded depth. A safepoint never falls inside a crossing (below).
- What the scopes are, and who grants them, is the host program’s policy, not the GOM’s. The GOM supplies the signatures, the hashes and the check.

**Scripts see everything.** A live scripting language is a user of the GOM, like actions, and is built on the same things.

- **Reflection:** every type by name or ID, with its scope, Type, parts, fields, notes, signatures, vtable, interfaces and type hash.
- **Objects:** walking from any root at a safepoint, reading any field by name, and following references. Where the identity layer is in use, a script can also find an object by its stable ID.
- **Calls:** a script calls an operation by name. The name is resolved once through the type table to a slot, and the call then uses the same tables as Zig, so it reaches native, Wasm and script implementations alike.
- **Definitions:** a script can define classes and implement interfaces at run time (`Registry.define`). Its implementations fill the tables with interpreter trampolines, so Zig can call script objects through `Dyn(I)` as well.
- Inspection covers the whole model, as Mnemopyx asked. Changes and calls out go through the same permission scopes as extensions. In Graven, changes go through actions, so that undo and saving see them.

**Safepoints and crossings.** A crossing into an extension or a script runs to completion before the model can be inspected or moved. Objects move only at safepoints, so handles and `Dyn` pointers held during a crossing stay valid. An extension or script that holds an object between calls keeps a handle, never an address. If the hold must outlast the session, it keeps an ID from the identity layer.

## Reactivity: an optional layer (design)

Reactivity is an optional layer over the base GOM, as identity is (Mnemopyx, 2026-12-19): a program that never imports it pays nothing, and the base type table, objects and serialization do not change. Fields noted `$state` are sources. A write to one is recorded, and what depends on it through references is brought up to date: memoized derived values are recomputed when read, reactive steps (Zig functions) run and may write further state, and the spread stops wherever a value comes out the same. It is the GOM’s side of the reactive runtime in [Reactive geometry and UI](https://claude.ai/artifact/RvihVjP214RcAkp12A7AmZ), applied to objects’ fields. Non-Zig scripting, ASTs and bytecode stay out of gom4z: zliveval remains a separate engine, reached from a reactive step. Built in gom4z on 2026-12-19 (below); Graven does not use it yet.

### Built (2026-12-19) and the defaults chosen

Mnemopyx approved the proposals and said proceed (2026-12-19). Built in gom4z, five stages, each with tests: `txn.zig` (19debc2), `react.zig` core (c065ae1), effects (ae7b516), concurrent propagation and deferred steps (43a2ce7), idle settling (a58c573). Graven is not re-pinned.

Where a question was open, the proposed default was taken:

- **Derived values live in the side table** (the memo table), never in the object’s part.
- **Object IDs are not dependency edges:** only references are.
- **Frames wait** for an inline propagation; deferred steps show pending instead.
- **A stale deferred result is dropped and its step rerun.**
- **A queued action is its own undo step**, linked to its cause (Graven’s side: `Job.cause`).
- **Post-update effects finish before the next action** (they run inside the safepoint).
- **At a run-time cycle, values written so far stand**; the nodes are flagged `error.Cycle`.
- **Only actions change structure:** steps cannot create or destroy objects or change references.
- **Follow-up chains are capped** at `txn.Rules.max_chain` (1000), as a last resort only. Loops are caught instead (Mnemopyx: dependency loops are a real issue; 55e6240): a follow-up job that sets its fields to values it already gave them in the same chain is going round, and one run more than max\_repeats (100) times in a chain is not settling. Either is stopped (what its origin asked for after is dropped) and recorded in Txns.loops. Loops between steps are refused at registration; loops between objects are flagged at run time (error.Cycle). Iterative calculation is built as an explicit opt-in (Mnemopyx: a nice feature, but only on request): see Cycles.

Not built yet: `.boundary`; effects on the pool (`.thread = .pool`); effects and deferred steps given as data; taking a run-time class’s functions out again (a script compiled anew); settling deferred steps (the settler never starts them). A derived value’s dependencies are recorded as it runs; a step’s are declared and checked by `check()`. Concurrency: a worker that reads anything not yet up to date in its part leaves that node to a serial pass after the rendezvous, so results are always those of a serial run; the allocator must be thread-safe.

### The layer and its tag

The layer is `gom4z.react` (its own file, `react.zig`), built over the registry and the reverse index (`Uses`), as `identity.zig` is. Its notes are in a tag of their own, read only by the layer, so the base `Notes` stays as it is:

```zig
pub const _react = .{
    .state = .{ "cells", "formats" },            // $state: sources
    .derived = .{ .bounds = boundsOf },          // $derived: memoized, pulled, never saved
    .cutoff = .{ .bounds = nearlyEqual },        // within(old, new); default: byte equality
    .boundary = true,                            // changes inside leave only through derived results
};
```

| In `_react` | Meaning | Rune |
| --- | --- | --- |
| `.state` | Fields that are sources. Written by actions and by reactive steps; each write bumps the object’s version and records the field. | `$state` |
| `.derived` | Field → pure `fn`, a memoized value computed from the object and what it reaches. Pulled when read; never saved. | `$derived` |
| `.cutoff` | Field → `within(old, new)`: whether readers need marking. | cutoff predicate |
| `.boundary` | The class’s changes reach outside only through its derived and written results. | boundary |
| `.param` | `$state` field → `.{ .min, .max }` (either may be left out): a parameter, meant to be set from outside. `Context.set` and `write` refuse a value outside its limits (`error.OutOfRange`); `React.params` lists a class’s. | `$prop` |

A run-time class (an extension’s, a script’s) gives the same as data (built 25 Dec): `React.registerClass(class, state, derived)` and `React.addStep(.{ .name, .on, .reads, .via, .writes, .call })`. Their functions are `Call`s, a context and a function pointer, so one Zig function can run any of a compiler’s. A `Call` is `serial` unless it says otherwise: only the thread the host’s calls come in on runs it, never a worker or the settler. A step may declare no reads; what it reads is recorded. Fields and derived values are then reached by name with their types from the type table: `Ctx.read` / `Ctx.write`, `React.read` / `React.write` / `subscribeTo`; a value of another type than the field’s is refused (`error.WrongType`). A run-time class’s objects start with its fields’ defaults. A reference held in `$state` is set by `React.writeRef`. A value read in the same transaction that wrote what it depends on is up to date: a write marks what is downstream at once, and writing the value a field has already marks nothing. Without the layer, `_react` is ignored.

### Definitions and contexts

Mnemopyx, 2026-12-26: “Engine is code that operates on context.” The layer is in two parts. `React` holds the definitions, one set for a program: the `$state` fields, derived values, steps and effects, the settings and the idle settler. It knows nothing of any object. `Context` is what is kept of one set of objects (a document’s, or a background job’s copy’s): its transactions (`Context.txns`), the nodes, what is dirty and what is observed. `Context.init(&react, al)` makes one, and any number of them share the definitions, on different threads if the definitions do not change meanwhile. What is defined after a context has objects reaches it at its next use (`Context.refresh`). In a derived value or a step, `Ctx.cx` is the context and `Ctx.cx.rt` the definitions; a host that keeps state of its own holds the `Context` in a struct and finds it with `@fieldParentPtr`.

A `Txns` holds one host’s transactions only. Its hooks and limits are `txn.Rules`, a constant that every `Txns` of a kind shares. `Registry.structure_guard` is a switch: objects of those types are made and destroyed only through a `Txns`, whichever document’s. There is one settler for a program, on one context at a time, the last to say it is idle.

### Reactive steps: Zig functions in the chain

A reactive step is a Zig function the layer runs when state it reads changes, and which may write state, whose writes propagate on in the same safepoint (Mnemopyx: state updates must chain into Zig functions that chain into further propagation). It is registered with what it reads and what it writes:

```zig
const recalc = react.step(.{
    .name = "sheet.formulas",
    .on = Sheet,                                  // runs per object of this class (or a derived one)
    .reads = .{ "cells", "formats" },             // its own $state fields that trigger it
    .via = .{ .{ "sources", "values" } },         // through a Ref field: the referenced objects' fields it reads
    .writes = .{ "values" },                      // $state fields it may write
    .run = recalcSheet,                           // fn (ctx: *react.Ctx, s: *Sheet) anyerror!void
});
```

- **Inputs.** `reads` names the object’s own `$state` fields; `via` names a reference field (its slots come from the pointer maps) and the fields read at the other end. Together they are the step’s static dependencies. A read the types cannot show (a lookup by name, a formula reaching another sheet) is declared as it happens with `ctx.read(obj, "values")`, which records a dynamic edge for the next run.
- **What it last was.** A derived value that cannot be worked out is an error to `read`. `rt.last(obj, name)` is the value it had when it last could be, for a program that goes on showing it, flagged; null if it never could.
- **Writes.** The step writes only through `ctx.write(obj, "values", v)` (or `ctx.mark(obj, "values")` after writing in place). Writes outside `writes` are refused (a panic in debug builds). A write equal to the field’s value is dropped (early cutoff), so nothing downstream runs.
- **What changed.** `ctx.changed()` lists the (object, field) writes that triggered this run, so a step can work incrementally (zliveval is given only the changed cells).
- **Ordering.** At registration the layer builds a graph of steps: step A comes before B when A writes a field B reads (directly or `via`). At a safepoint the dirty steps run in that order, each object’s run once; a run’s writes mark further steps, which run later in the same order. Derived fields stay lazy and are pulled whenever a step or a reader asks for them.
- **Cycles.** A cycle between steps at class level (A writes what B reads and B writes what A reads, or a step reading its own writes) is refused at registration, as zliveval refuses cyclic formulas. At run time a (step, object) triggered a second time in one safepoint (a loop through references between objects) stops propagation there: the objects are flagged with a cycle problem (as a sheet shows `#CYCLE!`) and the values written so far stand. Iterative calculation (built, opt-in, like Excel's): a step registered with .iterate = .{ .rounds = N } (or true: 100 rounds) can end a loop’s calculation (Mnemopyx: at least one step on a loop must be able to terminate it; the others need not opt in). A loop, between classes at registration or between objects at run time, is allowed when at least one step on it opted in; the read that closes it sees the last round's value, and the outer node runs round again until what it writes stops changing (the fields' cutoffs, e.g. a tolerance, decide what counts as a change), up to the largest round limit of the opted-in steps on it. Past that it is flagged error.NotConverging and the last round's values stand. A loop with no such step is still refused (error.Cycle).
- **Errors.** A step returning an error flags its object with the error; its writes from that run are kept or dropped by the step’s `.on_error` (default: dropped), and propagation goes on elsewhere.
- **Undo and saving.** Step writes are not actions: they are never recorded for undo; Graven’s undo (replay, sheet inverses) restores what the action did and the steps recompute downstream. A field only steps write is normally `.unsaved` (it is rebuilt on open), unless saving it is cheaper than recomputing (a solved sketch); then the step must be deterministic.

### Direction, subscribers and push-pull

**Direction** (Mnemopyx, 2026-12-19): references point *upstream*, toward the `$state` fields a value depends on; state changes propagate *downstream*, toward the subscribers interested in them. “Upstream of X” is what X reads; “downstream of X” is what reads X. The rest of this design uses the words only this way.

**Push-pull** (Mnemopyx, 2026-12-19: where no active subscriber is downstream of a state update, propagation along that path may be deferred until requested). This is the model of Svelte 5 and signals libraries:

- **Push:** at the transaction’s end a write only marks what is downstream of it dirty.
- **Pull:** only paths reaching an active subscriber recompute at once. Everything else stays dirty until something reads it, and that read pulls just what lies upstream of it.
- **Active subscribers** are registered with `react.subscribe(obj, field)` and dropped with the returned handle: post-update effects (while registered), a view showing an object (a visible viewport, an open sheet, a Browser row in view), and, while they run, saving, export and the verifier, which pull everything they read current first. A view scrolled away or a closed tab unsubscribes, and what only it observed stays dirty.
- **Steps are pulled too.** A step runs at the transaction’s end only if something observed lies downstream of it; otherwise it runs when a read reaches it. Its declared writes keep it in order: reading a field a dirty step writes runs that step first.
- **Costs:** a large subgraph no one observes costs only the marking per action. The rendezvous waits only for observed paths. Deferred steps (`.cost = .deferred`) are still started only when observed.

### Idle settling

Dirty branches no subscriber observes are brought up to date on a low-priority background thread when nothing else is running, so switching to another context needs fewer sudden recalculations (Mnemopyx, 2026-12-19). Push-pull decides what *must* run at a transaction’s end; idle settling uses spare time for what probably will be asked for next.

- **When.** The settler starts when no transaction is open or queued, no input event has come for a short while (default 200 ms), and the frame loop is idle. It runs on one thread at the lowest OS priority to begin with.
- **What first.** Dirty nodes are ranked by how soon they are likely to be read: views in open but hidden tabs; recently active contexts, most recent first; what an upcoming autosave or export would pull; then the rest by graph distance from those. For each chosen node the settler pulls what is dirty upstream of it, in graph order, like any read.
- **Without threads** (a page; Mnemopyx, 2027-01-02: react in the browser): propagation and deferred steps run on the calling thread, so a slow deferred step holds the page up, and there is no settler. The host calls `Context.settle(most)` between frames instead, which settles so many nodes at the most. `examples/web` is built for `wasm32-freestanding` with the tests, and the tests are run with one thread too.
- **Results are staged, not written.** The settler never writes a field in place. Each node’s result goes to a staging area with the versions of the inputs it read, which is the rule deferred steps follow. Staged results are published at a settle point: a transaction the reactive layer opens itself while still idle, not an action, never in undo or the action log. A result is published only if its input versions still match; otherwise it is dropped and the node stays dirty. A pull that reaches a node with a matching staged result takes it instead of recomputing.
- **Preemption and cancellation.** When an action begins a transaction, it sets a cancel flag and waits only for the settler’s current node to finish, so nodes are kept short: a step too long for a node budget (the solver, OCCT) is settled only as a deferred step, on a snapshot of its inputs. A cancelled pass keeps the staged results it has; they are checked at the next settle point. Settling never delays an observed path, and the rendezvous never waits for it.
- **No new behaviour.** Settled values are the same values a later pull would compute, since publication checks the inputs’ versions. Settling changes when work is done, never what it gives. Effects do not run for settled nodes, as they have no subscribers; if a subscriber appears, its pull finds them clean or staged.
- **Power.** gom4z provides the mechanism and asks the host before each pass through a policy callback. Graven’s policy reads the platform’s power state (`graven_platform`): settle on mains power; on battery only above a charge threshold and never in the system’s low-power or energy-saver mode; stop under thermal pressure; and a budget of work per idle period. A Settings › Performance choice (Always, On mains power, Never; default On mains power) sets it.
- **Inspectable.** The inspector shows each node as clean, dirty, staged or settling, and the per-safepoint trace lists what each settle point published or dropped.

### The order of one safepoint

1. An action writes `$state` fields: each object’s version goes up and the (object, field) pairs are logged.
2. At the action’s end, push: everything downstream of those fields (derived fields and steps, transitively, stopping at boundaries) is marked dirty. Marking recomputes nothing and is cheap.
3. Observed pull: the dirty steps and derived fields on a path that reaches an active subscriber run now, in graph order; their writes are logged and pushed like the action’s. Dirty nodes no subscriber observes are left dirty.
4. When every observed path has delivered, the rendezvous completes, post-update effects run and the safepoint ends. A later read of a node left dirty pulls it then, recomputing only what lies upstream of it and is dirty, stopping wherever a recomputed value equals its memo.

Dependencies come from the type table, not from tracking every read: the pointer maps give references statically and `Uses` turns them around, so a change finds its dependents without a scan. The memo table is keyed by (object, field), holds the value and its inputs’ versions, and is never saved.

**Only what is due is looked at** (2027-01-02). `Context.due` holds the dirty effects and the dirty nodes with subscribers. Before, each safepoint went through every node there was, so that an event cost 0.8 ms beside 10,000 observed objects; now it costs the same 4 µs beside any number (release). The debug checks still go through all.

### Sheet calculation on the reactive model

The goal (Mnemopyx, 2026-12-19): sheet calculation moves onto this layer, formulas applied through zliveval on a state update.

- A sheet’s cells (sources, formulas, formats) are `$state`; its computed values are a field written by the step `sheet.formulas`.
- `sheet.formulas` keeps the sheet’s zliveval program (unsaved). On a run it hands zliveval the changed cells from `ctx.changed()`; zliveval recomputes only their dependents (its own per-cell graph, cutoff and `#CYCLE!`) and the step writes the values that changed.
- A formula naming another sheet reads that sheet’s values: zliveval’s reference provider calls `ctx.read(other, "values")`, so the other sheet’s step runs first and a change there runs this one.
- Things that read a sheet (a dial’s labels, a sketch parameter from a cell) are derived fields or steps reading `values`, so they follow without polling. The per-document `Model.sheet_calc` and its rebuild on shape change go away.

The same pattern later carries the sketch solver: a sketch’s constraints and parameters as `$state`, `sketch.solve` a step writing the solved geometry.

### The dependency graph, made explicit

The reference dependency tree must be explicit and well understood (Mnemopyx, 2026-12-19). The layer keeps it as data, at two levels, and shows it rather than leaving it implied by code:

- **Class level** (built at registration, fixed until a class or step is added): for each class, its `$state`, derived and step-written fields; which steps read and write them; which reference fields lead to which classes. Steps are ordered from it and class-level cycles are refused from it. `react.graph()` returns it, and it prints as text or Graphviz.
- **Object level** (kept at safepoints): nodes are (object, field) and (step, object); edges come from the pointer maps through `Uses`, from steps’ `reads`/`via`, and from dynamic reads recorded by `ctx.read`. `react.upstream(obj)` and `react.downstream(obj)` walk it.
- **In the inspector:** for the chosen object, what it reads and what reads it, by field and step, with each node’s version, stale mark, last run time and the thread that ran it. A trace per safepoint answers “why did this change?”: the action’s writes, then each step run, its writes and the cutoffs that stopped the spread.
- **Checked:** in debug builds `react.check()` compares the object graph with a fresh walk of the pointer maps, as `Uses.check` does.

### What is recorded of it

Mnemopyx, 2027-01-02: low-cost instrumentation, as a compile-time decision. The program’s root file chooses, as for `std_options`: `pub const gom4z_options: gom.Options = .{ .measure = .timed, .clock = now };` (`src/measure.zig`). What is not chosen is not compiled; off is the default, and tests have everything.

| `measure` | Records |
| --- | --- |
| `.off` | nothing |
| `.counts` | computations run, independent groups, computations in the largest, what threads left to be done serially, threads that took part |
| `.timed` | also the time of each stage (marking, effects before, working out the groups, updating, effects after), of the slowest group, and of waiting for other threads |
| `.traced` | also `Context.trace`, every node’s part in the last update |

`Context.takeCounts()` gives all since it was last asked, with the last update and the worst one; a host asks after each frame. The clock is the host’s, as a page has none of its own. The groups are worked out with one thread too, so that the figures say whether more threads would pay: `updating` cannot get shorter than `slowest`.

### Concurrent propagation

Block updates to independent parts of the model propagate on separate threads; each waits at a rendezvous for the dependents downstream of it to deliver before it proceeds (Mnemopyx, 2026-12-19).

- **Partitioning.** At the safepoint the written (object, field) pairs are the roots. The layer walks downstream from them through the object graph and splits what it reaches into partitions: connected parts sharing no object. Partitions run on separate threads and never touch the same object. A partition too small to repay a thread (a threshold in nodes) runs on the calling thread.
- **Scheduling.** Within a partition the (step, object) nodes form a graph in class-level step order. Each node counts its upstream nodes still to deliver; it becomes ready at zero and goes to a work-stealing pool (`std.Thread.Pool`). A node with several dirty downstream nodes fans out; one with several upstream nodes is a join.
- **Rendezvous.** The action that made the block update is the origin: it fans out to its partitions and waits at a rendezvous until every observed path in them has delivered, so the action’s safepoint ends only when all propagation inside it has. Joins inside a partition are smaller rendezvous of the same kind: a step on a sheet that reads two other sheets runs once both have delivered.
- **What a thread may touch.** A node writes only fields of the object it runs on, and only fields its step declares; each field has one writing step (two steps declaring the same field are refused at registration), so writes never overlap. It reads its own object, upstream nodes’ outputs (finished, ordered by the join) and fields not dirty in this safepoint (stable until it ends). A dynamic read of a dirty object not yet delivered waits for it, adding a join at run time; a wait that would close a loop is the run-time cycle and is flagged. Steps do not create or destroy objects or change references: structure changes are actions, so the graph does not change while propagation runs. Scratch memory is per thread.
- **Safepoints and moves.** Propagation runs inside the safepoint window: no action runs, objects are not moved or compacted, and `Uses` is only read. Moves, compaction and the reverse index’s updates happen before propagation starts or after it ends. Readers (a frame being drawn, an export) see the state before the action or the state after all of it, never a partition half done.
- **As built.** Each partition runs whole on one thread, paths that meet again included, and the largest one is how long it takes (Mnemopyx, 2027-01-02); nothing counts inputs across threads.
- **Where the threads come from** (Mnemopyx, 2027-01-02: “an interface: take and release”). `React.lender` is a `Threads` (`src/threads.zig`): `take(ctx, work) ?*Taken` takes a thread and has it run the work, `release(ctx, thread)` returns once that is done and gives the thread back. Null from `take` means there is none, and the work is run on the calling thread. The work says what it is: `.propagation`, a share the caller waits for, or `.deferred`, a deferred step’s computation, which the host may accept and run later. `Threads.started` (the default) starts a thread for each; `Threads.none`, and any build with one thread, has none. There is no pool yet: that is for when measurements ask for one. The idle settler still has a thread of its own, if a host starts it.
- **Determinism.** The result does not depend on thread timing: a node runs only when all its inputs are final, and writes are disjoint, so the values equal those of running the graph in order on one thread. Traces, problem flags and error lists are merged at the rendezvous in graph order (step order, then object index), so two runs give the same trace. A single-threaded build or target runs the same graph in that order.
- **Costly steps.** A step marked `.cost = .deferred` (the sketch solver, OCCT solids) is not waited for. At the safepoint it is given its inputs’ versions and runs on a background thread; its output fields are marked pending, and readers see the previous value marked pending. When it finishes, its writes are committed at the next safepoint if the inputs’ versions still match, and propagate on from there like any write; if an input changed meanwhile, the result is dropped and the step runs again with the newer inputs. Inline steps (the default) are waited for at the rendezvous.

### Effects

The GOM’s reactivity shares most of the goals of Svelte 5’s, so it has effects too: functions run because state they read changed, for what lies outside the object graph (Mnemopyx, 2026-12-19). A step writes state and is part of the propagation; an effect writes nothing in the graph.

```zig
const redraw = react.effect(.{
    .name = "canvas.invalidate",
    .on = Canvas,                    // per object of this class; null: one effect for the whole model (an effect root)
    .reads = .{ "panels" },
    .via = .{ .{ "sheets", "values" } },
    .when = .post,                   // .pre: before propagation applies; .post: after the rendezvous
    .thread = .main,                 // .main (default) or .pool
    .run = invalidateCanvas,         // fn (ctx: *react.EffectCtx, c: *Canvas) ?react.Teardown
});
```

- **Pre-update effects** (`.when = .pre`, Svelte’s `$effect.pre`) run at the safepoint after the action’s writes are logged and before any step runs. They see the action’s new `$state` and the previous outputs of steps and derived fields. Uses: keep what is about to change (old bounds for an animation, a scroll or caret position to restore, an old value for the trace), and cancel deferred jobs whose inputs just changed.
- **Post-update effects** (`.when = .post`, Svelte’s `$effect`) run after the rendezvous and the merge, when every inline step has delivered, so they see one consistent state. Uses: invalidate render caches (glyph atlas entries, 3D meshes, MSDF fields, sheet cell layouts) and ask for a redraw; notify extensions, scripts and MCP clients that subscribed to objects; mark the document changed for autosave; refresh the Browser. A deferred step’s results bring their post effects at the safepoint where they are committed.
- **Dependencies** are declared like a step’s (`reads`, `via`), with dynamic reads recorded by `ctx.read`. `ctx.untrack(fn)` (Svelte’s `untrack`) reads without making a dependency, and `ctx.peek(obj, field)` reads one field that way.
- **No writes to state.** An effect’s context has no `write`. `ctx.dispatch(action)` queues an action instead, run after the current safepoint as an action of its own, with its own undo entry and its own propagation. A chain of dispatches deeper than a limit (default 8) is stopped and flagged, as Svelte stops an effect loop.
- **Teardown.** `run` may return a `Teardown` (a function and its context). It runs before the effect runs again for that object, when the object is destroyed, and when the effect is unregistered (an extension unloaded). All teardowns due at a safepoint run before any of that safepoint’s effects.
- **Threads.** Pre effects run on the action’s thread, before the fan-out. Post effects run on the main thread by default, since render caches, the UI and extension calls live there; `.thread = .pool` lets an effect that touches only its own object’s cache run in the pool, joined before the safepoint ends.
- **Ordering.** Effects run in graph order: upstream objects before downstream, then by class-level order, then by object index, so their order is the same every run. Pre effects all run before any step, post effects all after the last inline step. Effects never run while a partition is half done.

### Events (built 2027-01-02)

State says how things are; an event says that something happened. Two writes of a `$state` field in one transaction are one change, but two key presses are two. Mnemopyx, 2027-01-02, chose to carry user events through the reactive layer all the way, with Svelte 5 as the model, where `onclick={handler}` keeps its steps in `$state` and “let each click drive it through transitions”.

```zig
_ = try react.handler(.{
    .name = "line.press",
    .on = LineTool,
    .event = Press,          // any type in the type table
    .hears = "open",         // optional: a bool, $state or derived
    .run = onPress,          // fn (cx: *Context, t: *LineTool, e: *const Press) anyerror!void
});
const heard = try cx.send(Press{ .at = at });     // to all who hear it; or cx.sendTo(obj, event)
```

- **Called once for each event,** at once and in the order the objects came, inside the sender’s transaction (one of its own if none is open). A handler may write as an action may (`Context.set`), and read what it has written.
- **Who listens follows from state.** `hears` is worked out as the event is sent, before anybody is called, so what one handler changes counts from the next event on, in the same transaction too.
- **One that fails** keeps nobody else from hearing, and what it had written stands, as in Svelte. The sender gets the first error.
- **Not from a handler or an effect** (`error.Busy`). An effect dispatches, as it does for any write; that follow-up runs before the host’s next call. So a state machine moves on events by a handler, and on changes of state by an effect and what it dispatches, and needs no kind of node of its own.
- **As data** for a class or an event known at run time: `addHandler`, `sendValue`. `React.remove` takes out a handler, a source or an effect; another may then have its name.
- **Slower work** goes in a queue. `Queue(T, .{ .room, .spare })` (`src/queue.zig`) never holds up who puts things in. The newest may be merged with the last that waits. A full one takes nothing more until it was emptied, and tells with the next how many were missed. Its `counts` are those of a link between scopes: what came, merged and was taken, how long it waited, and how long the receiver had it.
- **Whom to blame** is in `Context.takeCounts`, where the program chose to have it recorded: events sent and heard, how long handlers took, and the handler with the longest call.

### Sources (built 2027-01-02)

What is kept up to date from outside (a timer, a device, a socket) need only be at work while somebody looks: Svelte’s `createSubscriber`. `react.source(.{ .name, .on = C, .of = "temperature", .start })` calls `start` when the first subscriber or effect comes to depend on `of`, directly or through derived values, and the teardown it returns when the last has gone. That is looked at when a transaction ends, and at once when somebody subscribes or unsubscribes outside one. A plain read starts nothing. `start` writes nothing itself: what it starts writes later, in a transaction.

### Svelte 5 terms in the GOM

| Svelte 5 | GOM | Difference |
| --- | --- | --- |
| `$state` | `_react.state` field | A plain struct field, no proxy; written by actions and steps, found by the type table. |
| `$state.raw` | every `$state` field | No deep proxies: depth comes from reference fields to other objects, each with its own state. |
| `$derived`, `$derived.by` | `_react.derived` field → `fn` | The same lazy memo; a `.cutoff` predicate besides equality. |
| (none; writing state in `$effect` is discouraged) | reactive step | A declared, ordered writer of state, part of the propagation, refused when cyclic. |
| `$effect.pre` | `react.effect(.{ .when = .pre })` | Before steps run, on the action’s thread. |
| `$effect` | `react.effect(.{ .when = .post })` | After the rendezvous; main thread by default. |
| teardown returned from `$effect` | `Teardown` returned by `run` | Also on object destroy and extension unload. |
| `$effect.root` | `react.effect(.{ .on = null })` | One effect for the model, torn down when unregistered. |
| `$effect.tracking()` | `ctx.tracking()` | Whether a read now makes a dependency. |
| `untrack` | `ctx.untrack(fn)`, `ctx.peek` | Same. |
| batching until a microtask; `flushSync` | one action = one batch; its safepoint flushes; `react.flush()` forces one (tests) | Batches are actions, so undo and the action program follow them. |
| `tick()` | `react.settled()` | Returns when the safepoint and its post effects are done (deferred steps aside). |
| `onclick={handler}` | `react.handler`, `Context.send` | Called once for each event. Who listens is a `bool` of the object’s, where in Svelte it is what is rendered. |
| (none) | `Queue` | For a receiver that comes to events in its own time. |
| `createSubscriber` | `react.source` | The same. |
| `$inspect` | the inspector and the per-safepoint trace | The graph itself is shown, not only values. |
| dependencies tracked at run time | static from the type table, dynamic only for lookups | Known before anything runs, so partitions and order can be planned. |

### Actions, transactions and the GOM

Worked through with Mnemopyx on 2026-12-19. Design only: nothing here is built.

An action used to play four roles at once: a transaction over the object graph, the only writer of structure, the unit of undo and of the saved log, and a typed operation applying by class and interface. They are now split as follows.

**Transactions are in gom4z.** A transaction is generic: any program using the GOM with reactivity needs a moment where “the writes are in, now propagate”. The transaction is an optional `txn.zig`, which `react` requires:

- `begin` opens it. Field writes are logged for propagation, and structural changes (create, destroy, retargeting a reference) are allowed only while one is open (a debug check).
- `end` closes it. That is the safepoint: push marks downstream dirty, observed paths are pulled, the rendezvous waits for them, and post-update effects run.
- Because structure changes only inside a transaction, the dependency graph is never rebuilt mid-propagation.
- **No revert and no generic undo.** Mnemopyx is not comfortable using transaction revert as a general undo mechanism yet. The log keeps no before-images. Revert may be tried later as an experiment, perhaps first only to abandon a failed or cancelled transaction.
- **What an undo kept elsewhere needs (built 2027-01-02, for atk4z’s actions kit).** Still no before-images here. `takeOut` destroys an object as far as any hook can tell but does not free it, `putBack` has it there again at the same address, and `free` lets it go for good. `cutBack(mark)` drops what the open transaction logged since `mark`, once the caller has put the values back: `end` hooks hear nothing of it, and a hook’s `cut` lets the reactive layer forget what it worked out meanwhile. A host that writes fields itself asks `Context.mayWrite` and tells `Context.wrote`. `Txns.usersOf` is the reverse index as the open transaction has it so far.

**Undo stays in Graven, as now:** replay, plus the inverses sheet edits have. Step writes and derived values are never recorded for undo; after an undo they recompute downstream.

**Named actions stay in Graven (agreed by Mnemopyx).** An action is Graven’s unit of user intent: its name, keys, menus and icons, permission scopes, the classes and interfaces it applies to, and its entry in the saved action program. None of that is generic, so the registry is Graven’s, a user of the GOM. The link is one rule: running an action opens a gom4z transaction, the action writes and restructures inside it, and closing it triggers propagation.

On 2027-01-02 Mnemopyx decided that the machinery for actions and undo is copied into atk4z and worked on there, and that Graven moves to it later. It is a user of gom4z there as it was in Graven.

**Effects queue Graven actions (agreed).** Effects cannot write state. `ctx.dispatch(payload)` hands the payload to a queue the host gives `react`; Graven’s turns it into a named action. Each queued action runs as its own transaction and is its own entry in Graven’s undo history, linked to the action that caused it. Without a host, gom4z runs a dispatched closure in a new transaction.

**Later:** once gom4z has function types and interfaces (Extensions and scripting), an action’s signature could be a GOM fn type that extensions and MCP check by type hash. The registry itself would still stay in Graven.

### What gom4z needs

| Piece | Where | Size |
| --- | --- | --- |
| `_react` tag read at registration (and as data for run-time classes) | `react.zig` | small |
| A version per object in a side table keyed by address (objects carry nothing extra) | `react.zig` | small |
| Change log per safepoint: (object, field) written, by actions and steps | `react.zig` | small |
| Step registry: reads, via, writes; class-level step graph, cycles refused | `react.zig` | medium |
| Push marking over `Uses` and each object’s derived fields, stopping at boundaries; the step queue in graph order | `react.zig` over `uses.zig` | medium |
| `Ctx`: read, write, mark, changed; dynamic edges; run-time cycle and error flags | `react.zig` | medium |
| Memo table (object, field) → value, input versions; pull with early cutoff | `react.zig` | medium |
| Steps and derivations for an extension’s classes (a Wasm export as `run`) | with Extensions and scripting | later |
| Graph as data: react.graph(), upstream/downstream, text and Graphviz dumps, per-safepoint trace, react.check() | react.zig (shown by Graven’s inspector) | medium |
| Partitioner, ready counts, work-stealing pool, rendezvous and joins, merge in graph order | react\_sched.zig | large |
| Deferred steps: pending marks, version check on commit, rerun | react\_sched.zig | medium |
| Effects: pre and post queues in graph order, teardowns, untrack/peek, dispatch queue with a depth limit, flush/settled | react.zig | medium |
| Transactions: begin/end (end = safepoint), write log for propagation, structure changes only inside one (debug check), dispatch queue interface; no revert | txn.zig (required by react) | small |
| Idle settler: ranking hook, staging with input versions, settle points, cancel flag at node boundaries, power policy callback | react\_sched.zig | medium |

### When a `$state` field can be trusted (2026-12-21)

There are two kinds of `$state` field. **Sources** are written by actions: `Txns.set` writes the field in place at once and logs the write. **Step outputs** are written by steps.

- **Sources** are always current in the struct. Outside a transaction nothing writes them.
- **Step outputs during an action** still hold the previous transaction's result. Reading one through `get` pulls it up to date.
- **At the transaction's end,** a step's writes are held aside and applied when the step returns, and dropped if it fails. Concurrent parts are merged in graph order at the rendezvous, so nothing sees a half-written state.
- **After the end,** what an active subscriber observes is current. What nobody observes stays dirty: its struct bytes may be stale until read through `get`. `poison_dirty` makes such a read visible (see Debugging reactive state).
- **Deferred steps** leave the last committed result in place until theirs commits, at a later safepoint and only if its inputs still match. **Idle settling** publishes only at settle points.

So, outside a transaction, the struct holds a consistent snapshot of what has been observed. Sources are always current, and unobserved step outputs may lag.

### Derived values in the side table (as built)

A derived value's result is kept by the layer, never in the object: `Context.nodes` maps (object, cell) to a node holding the result's bytes (`memo`), `dirty`, the `deps` recorded as it last ran, `changed_at` / `verified_at`, and any error.

- **A read** returns `memo` when the node is clean. When it is dirty, the read runs the function, records its reads as the new `deps`, and compares the result with `memo` by the cutoff. If they are equal, the old result is kept and nothing downstream reruns.
- **The reasons** are that layouts and files never change when a class gains or loses a derived value, it costs nothing for classes never read reactively, and undo, copies and saving can never capture a stale cache. The cost is a hash lookup per read.

### Planned changes (2026-12-21, not built)

- **Typed access in the self-method style:** `c.get(self, .level)` and `t.set(self, .level, 50)`, with the class taken from `self`'s type, the field an enum literal checked at compile time, and the object found from `self`. This replaces `c.get(c.self(), Gauge, "level")`.
- **No allocation per recompute:** a fixed-size result is computed into a scratch buffer and copied into `memo` only when it changed.
- **Graven re-pin:** `sheet_react.zig` writes `edits` directly, on purpose; it moves to `setQuiet`, or `check_writes` reports it.

### Open questions

*The defaults chosen when this was built are under "Built (2026-12-19) and the defaults chosen". They stand until Mnemopyx decides otherwise.*

- Is a derived value stored in the part (fast to read) or only in the memo table (parts stay the size of their Zig structs)? Proposed: the memo table, with a class allowed to keep a step-written field in place.
- May a whole class be marked `$state` (every field a source), or only fields?
- Can an object ID (through the identity layer, when both layers are on) count as a dependency edge, or only references?
- At a run-time cycle, should the values written so far stand (proposed) or the whole safepoint’s step writes be dropped?
- Should only actions change structure (create or destroy objects, change references), as proposed, or may a step create objects that are published at its join?
- While an inline propagation runs long, does a frame wait for it (proposed), or draw the state before it, which needs that state kept?
- A deferred step’s result that is stale on arrival: dropped and rerun (proposed), or committed, then rerun?
- Does the propagation pool share threads with Graven’s other jobs (3D mesh jobs, glyph fields), or have its own? The host decides, as it lends the threads (`React.lender`, 2027-01-02).
- Should post effects run before the safepoint closes (proposed: yes, so `react.settled()` covers them) or after, overlapping the next action?

## Classes a reader lacks (built 2026-12-20)

A file carries its type table, so a class the reader does not have is defined at run time from that table (`binary.Define`). It extends the nearest class the reader has, and its part is laid out from the file's fields, in the file's order. The object then loads as itself: code that knows only the base class sees it as that base class, the inspector and Properties show its own fields by name and type, and writing it back produces the same values under the same class name. Value types it needs (structs, enums, tagged unions, optionals, arrays, slices, references, numbers) are defined the same way, laid out by Zig's rules (a union's tag and payload placed as `layout.unionOf` says, reached through `Union.active/payload/activate`). An untagged union, or an opaque type cannot be defined from a table, nor can a reference to a class still being defined, so a class needing one is refused (`error.UnknownClass`), unless what is unknown is kept (below): then the class is defined without that field, and the field is kept. A type saved through a codec is defined as its form in files. Graven's `Geometry` union (an element or a composite: what layers and selection groups hold, Mnemopyx 2026-12-20) can therefore sit inside a composite type an older Graven lacks. `ReadOptions.types_al` is the allocator the registry is freed with.

## What a reader does not know, kept (built 2026-12-26)

Mnemopyx, 2026-12-26: "Fix the dropping of unknown fields at save time." A program that reads a newer one's file and saves it writes back what it did not know (`src/kept.zig`, `ReadOptions.kept`, `WriteOptions.kept`, one `Kept` for a set of objects):

- **What is kept:** fields a struct lacks (at any depth: in lists' items, optionals, unions, forms of their own), enum names and union fields it has no name for, values of a kind it cannot take, classes between two it has. Each as the file had it: its bytes, the descriptors saying what they are, and its references as references, so they follow their objects and keep alive those only they reach.
- **Where:** beside the objects, by object and the way to the value from there. Nothing is added to the objects or the type table, and a file with nothing unknown costs nothing.
- **In a file:** values are written as ever, by the writer's own types. What is kept is a section of its own before them, each entry saying which value of the file it belongs in (`binary.zig` has the bytes). A reader that knows it puts it in its field; one that does not keeps it again.
- **Edits:** a value changed keeps what was kept in it. A list's items are matched by their `id`, else by what they hold, else by place where as many are left as there were. An unknown enum name or union field goes back only while the value read in its place is unchanged.
- **Copies:** `Kept.copyFrom` after a `Copier` has finished.
- **Sets of files:** each object's number in the set (`Outside`) is now in its file, so a reader need not count nested objects the way the writer did (it could not count those in fields it lacks). `Kept.markListed`: a kept reference to an object the program lists, and has since deleted, is written as none.
- **Fields removed on purpose:** named in the type's `_gone` (`pub const _gone = .{ "size" };`), else an older file's are kept as if they were newer. What an `_upgrade` asks for (`Old.get`) is not kept either.
- **Limits:** an object made as a copy of another does not get what was kept of it; an item with no `id`, changed while the list's length also changed, loses what was kept in it; `_upgrade` runs again when the newer program reads the file, so it must do nothing where there is nothing older to bring over; value files (`writeValueFile`) keep nothing; JSON does not show it (`dump` does).

Why (Mnemopyx, 2026-12-20): "I only approve composite as having types because we now ship a type schema. We can introduce new composite types that work in older app versions." And: "All composite types are unknown except to their build routine." In Graven, composite (parameterized builder) objects such as a polygon are each a class extending `Composite`. Only the type's build routine knows the class. Everything else works through the base class and the schema. The members (geometry, constraints) are saved, and their lengths and angles are formulas over the parameters, so changing a parameter works in any Graven, including one that never saw the type. Only creating the object needs its build routine. Adding or removing members of a composite whose build routine is absent (a parameter that changes how many there are, such as a polygon's side count) is not supported for now (Mnemopyx, 2026-12-20): that parameter shows read-only.

## Values held out of line (built 2026-12-20)

Mnemopyx, 2026-12-20: "some field values will be pointers to data in an arena. I think object transforms are like that." A field `x: *const T` or `x: ?*const T` (T a value type, not a class or a class's part) is a value held out of line: saved as the value it points to, read into the data allocator (the document's arena). Null costs one pointer, so an optional transform can sit on almost every class. Edits allocate a new value and swap the pointer, never change one in place, so undo, snapshots and objects sharing one stay right. A mutable pointer (`*T`, as in a list's `[]*T`) is an object's identity, never saved as a value.

## Units (decided and built 2026-12-20)

Mnemopyx, 2026-12-20: units follow Numbat's way of declaring them, and "each new unit [is] a new type, not a new value in an enum"; "Length and Angle [are] more like interfaces for the unit type, determining how it may be used"; interfaces carry dimension exponents underneath ("A is much more useful" than interfaces listing only their operations); units supported by STEP files are always available. Built in `src/units.zig`, to be put into effect and judged in use. This replaces the earlier design here (magnitudes stored in a canonical unit, the typed unit as a display hint in a side table).

- **A unit is a type of its own**, declared with what one of it is worth in coherent SI (`declare(.{ .name = "hand", .symbol = "hh", .dim = …, .factor = 0.1016 })`; Numbat: `unit hand: Length = 4 in`). The built-in ones are at fixed places (`units.mm`, `units.inch`, `units.deg` …); extensions and users declare more at run time.
- **Interfaces** (`Iface`: Length, Angle, Area, Speed, Density, Energy, Torque …) name dimension exponents (`Dim`: the seven SI bases and angle, its own dimension with honest exponents, packed in one `u64`). A unit implements an interface when the exponents match and it declares no other: joule declares Energy, so a Torque field refuses it, while N·m (a product, declaring nothing) fits either. Products and quotients need no declaration: `Length / Time` is a Speed. Extensions declare interfaces too (`declareIface`).
- **A value keeps the unit it was given** (`Quantity`: `v: f64` and `unit`, 16 bytes). `1 in` stays exactly 1 in; geometry reads `q.in(units.mm)`.
- **Results:** `add`, `sub`, `order` convert the right side to the left's unit (`20 mm + 1 in = 45.4 mm`; for °C/°F the right side is a difference). `mul`, `div`, `pow` merge a right factor into a left one of the same dimension, converted to the left's unit (`20 mm * 1 in = 508 mm²`), and keep the others as written (`300 mm / 2 min = 150 mm/min`). A unit made so (`mm²`, `mm/min`, `g/cm³`) is itself a unit, made the first time it is needed.
- **STEP's units** are all built in: the SI units (si_unit_name) with the 24 SI prefixes (on SI-marked units only, never by guessing: `mm` is a millimetre, `min` a minute, `mil` a thousandth of an inch, `kin` refused), inch, foot, yard, mile, mil, microinch, degree, radian and its parts, °C, °F, litre; and point, pica, percent, minute, hour, turn. No unit takes its size from context: `u`, em and % of a parent are values formulas read (Mnemopyx, 2026-12-20: "scaling is code"; context unit `u` dropped).
- **Typed fields:** `Measure(iface)` (`units.Length`, `units.Angle`, `units.Speed` …) holds a number and a unit implementing the interface, checked on the way in (`from`, `parse`: `error.DimensionMismatch`).
- **Numbers whose type says their unit:** `Number(f64, "mm")` (2026-12-25) is an f64 in memory and in a call, and another type than `f64` or `Number(f64, "in")` in the type table and in a function type's shape. It is for signatures that name their units, such as a script's functions called from Zig; `from` and `quantity` convert, nothing does by itself.
- **Saved** through the codec hook as `{ v, unit: "<symbol>" }` (`"mm/min"`), in JSON and binary files alike: a file names every unit it uses, and reading parses the symbol (a made unit is made again).
- **Text:** `Quantity.parse("2in" | "2″" | "150 mm/min" | "9.81 m/s^2" | "1.24 g/cm³", default)`, a bare number in the default; `format` gives up to six significant digits (`25.4 mm`, `45°`, `120%`). `unitsOf(iface)` lists the built-in units a pop-up offers.
- **Multiples of π radians** (Mnemopyx, 2026-12-20: "PI rad as an angular unit"): the built-in unit `πrad` (`units.pirad`, aliases `pirad`, `π rad`). `parse` takes "π/2", "-3π/4", "2π", "pi/2", "3*pi/4", "0.5 πrad" as that unit, so a radian angle is held exactly (π/2 is 0.5 πrad); `format` gives a fraction with a denominator up to 12 ("π/2", "3π/4"), otherwise a decimal ("0.1234π"). Degrees stay the default angle unit.

Next, to see how it works in use: Graven's fields onto `Measure` (one first), `measure_units` and zparades' `Unit` enum retired, zliveval's values carrying a `Quantity`'s unit. Still to decide: a space's default units and bare numbers, relative values (`+2pt`, `120%` of a reference), whether unit types join the type table as distinct types (`Type.distinct`) so a file's descriptors carry their declarations, and rational exponents.

## Objects carry no type (built 2026-12-20)

Stage 0 as decided above: `Obj` (`ptr`, `type`) replaced `*Header` everywhere; `RefSlot` is a reference as objects hold it (address and type: 16 bytes on 64-bit targets, 8 on 32-bit) and `Ref(C)` has its layout (`ref.obj()`, `Ref(C).of(obj)`, `ref.slot()` for `Txns.setRef`, `a.eql(b)`); `Instance(C).obj(r)` gives a static or stack object; `Registry.segmentOf(obj)` reads the debug side table. Files keep their shape: a reference is still written as an object's number.

## Functions (built 2026-12-20)

Calling statically compiled code from code made at run time, and back (Mnemopyx: “The canonical GOM example would be a calculator REPL that allows local assignment and calls into std.math functions using a very minimal Zig wrapper.”, then “Proceed with the functions track.”). Opt-in, needing the source tagged, as classes are (Mnemopyx: “For now, the GOM is entirely opt-in and requires the ability to modify source code to tag structs and functions for comptime generation of runtime objects.”). `src/fns.zig`:

- **Function types are types.** A Zig `fn` type is a `.@"fn"` in the table (parameter types, result type, whether it may fail; no size). A function as a value, `Fn(F)`, is a `.function` of that signature: a thunk and its context, two pointers, never saved. `Registry.define` makes one at run time from a `TypeDef`. The signature's hash is its shape (`serial.shapeHash`: parameters and result by shape, named types by name, counts little-endian), so code compiled elsewhere computes the same; whether it may fail is not hashed, since every call through a thunk may fail.
- **Exposing.** A namespace or class declares `pub const _fns = .all;` (every public non-generic function and constant) or a list of names. `Functions.expose` reflects over it at compile time and generates, per function, a thunk with one uniform signature, `fn (ctx, args: []const *const anyopaque, ret: *anyopaque) anyerror!void`, that unpacks the arguments by their static types and calls the function directly. Generic functions (most of std.math) are instantiated first: `fns.at(std.math.sqrt, .{f64})`. Reflection reaches any imported namespace's public declarations (std.math has 121 public functions, 116 generic), so foreign code is exposed by a wrapper listing instances, without editing it.
- **Calling.** `Functions.call` checks the argument types against the signature, then calls the thunk. `Fn(F).bind` checks a function's hash against `F`'s and gives a typed `call(.{…})`.
- **Methods.** A function taking `*C` or `*const C` first (`C` a class) records `C` as its receiver; `Functions.callMethod(obj, …)` checks the object is a `C` (or extends it) and passes its `C` part.
- **Functions made at run time.** `Functions.define(scope, name, sig, thunk, ctx)`: a script's function, its closure in the context. Zig code takes it as an `Fn(F)` once the hashes agree.
- **Interfaces** are types in the table: see [Interfaces](#interfaces-built-2026-12-28).
- **The calculator** (`examples/calc`, `zig build calc`): `math.zig` is its whole Zig side (std.math exposed, plus `integrate`, `root` and `slope` taking `Fn(fn (f64) f64)`). At the prompt, `x = …` assigns a local and `f(x) = x^2 + 1` defines a function (a run-time signature, a thunk evaluating the body with its parameters bound); either kind is handed to `integrate`, which calls back through the thunk.
- Not yet: functions in files (they are never saved), Wasm thunks (the same `Thunk` shape over calls into Wasm), more than 3 parameters in `at`.

## References by place and anonymous type names (built 2026-12-21)

A value that is not an object can still be referred to by its place in a list. A field noted `.{ .index_of = T }` holds an int naming `items[i]` of the nearest list of `T` its owner holds; its maximum value means none. zparades notes a sketch's geometry, constraint, group and unknown numbers this way, after Mnemopyx chose (21 Dec) union values in a typed list over one object per element. `format` shows such a value as `@n`.

A type the source never named (`kind: union(enum) { … }`, a union's `struct { … }` payloads, what an optional or slice holds) is named by where it is: `Geometry.kind`, `Geometry.kind.circle`, `Geometry.kind.tag`, `DrawnPath.stroke.item`. The compiler's own names (`Geometry__union_7415`) moved with any edit to the source, and files carry type names.

## Fields by name, scoped classes (built 2026-12-21)

`Registry.fieldOf(obj, name)` finds a field of an object through the type table: in its own part or any part above. `number` and `setNumber` read and write ints, floats, bools and enums as f64. `clone` copies an object's bytes into a new one. These let code work on a class it does not know, such as a composite type that only a file described, by its parameters' names.

A class may name its scope: `_class = .{ .scope = "zparades" }` puts it in that namespace from the root, made on first use. A library's names then never clash with its host's: `zparades.Dial` sits beside Graven's `Dial`. Files carry the qualified name.

## Reflection shaped like `@typeInfo` (built 2026-12-21)

Mnemopyx asked how far run-time reflection can be made to look like Zig's compile-time reflection. `src/reflect.zig` has two reflectors with one interface: `reflect.ct` over Zig types and `reflect.Runtime` over a registry. `typeInfo` returns the same union, `TypeInfo(H)`, for both, shaped like Zig 0.17's `std.builtin.Type` (parallel `field_names` / `field_types` / `field_attrs`, `tag_type`, `field_values` …), with `H = type` at compile time and `TypeId` at run time. Both have `typeName`, `sizeOf`, `alignOf`, `offsetOf`, `hasField`, `FieldType`, `isA`, `field(v, name)`, `kindOf(v)`, `eachChild(v, ctx)` and readers for leaf values (`int`, `float`, `boolean`, `tagName`, `bytes`, `refObj`). Generic code takes either as `R: anytype` and is written once. The tests dump the same value through both reflectors and get identical text. A class reflects as one struct of all its parts, root class first, offsets from the object's start, with `base` naming the class it extends. A class defined at run time reflects the same way. `Runtime.toComptime(types, id, ctx)` goes back from a run-time ID to a compile-time `type`.

The differences that remain are in Zig's language rules, not in the table:

- **Switching on a value's type.** A function returning `type` cannot take a run-time value, so generic code switches on `R.kindOf(v)`. That function is `inline`, so with `ct` the result is still known at compile time and only the matching prong compiles.
- **Loops.** `inline for` can't loop over a run-time list, so field, element and payload visits go through `eachChild`, which unrolls for `ct` and loops for `Runtime`.
- **Missing fields.** Where Zig gives a compile error for a missing field, both reflectors return null.
- **What the table cannot hold.** `comptime` fields, `type`, generic and inline functions, vectors and undeclared declarations. `ct` reports these as `.@"opaque"`, as the table does. Error sets are their numbers.
- **gom4z's own kinds.** `.ref`, `.function` and `.namespace` have no `std.builtin.Type` counterpart.

## Debugging reactive state (built 2026-12-21)

Mnemopyx: "Any Zig runtime support we can get for debugging is appreciated." A `$state` field is a plain field, so the two mistakes the type system can't catch are a plain write (`g.level = 5`, which logs nothing and propagates nothing) and a plain read of a step output left dirty, which gives a stale value. Two checks in `react.zig` cover them:

- **`check_writes`** (on in debug and safe builds). Each safepoint compares every `$state` field with the bytes the last safepoint left. A field that changed with no logged write is reported as a problem (`error.WrittenOutsideTransaction`) and logged by name (`Sheet#0.input`). It is only reported: the check never changes what runs. `setQuiet` writes a field on purpose without propagating. Graven's sheet runtime does this for `edits`, so it should switch to `setQuiet` when it is next pinned.
- **`poison_dirty`** (opt-in). After each safepoint, a step output nobody observed, and so left dirty, has its field filled with 0xaa (Zig's `undefined` pattern) and marked undefined for Valgrind's memcheck. Its real bytes go back when it is pulled (`get`) or at the next safepoint. A stale read then shows as garbage, or under Valgrind as an error with the reader's stack trace, instead of as a plausible old number. It's opt-in because anything that copies an object's bytes directly, such as a snapshot or a writer, sees the pattern too.

## Methods and dispatch (built 2026-12-21)

Built in `src/methods.zig` after Mnemopyx chose it (21 Dec), composites first. These are the conclusions of the 21 Dec discussion: Mnemopyx asked how to simplify extending base functions, how Graven benefits from single inheritance, which inheritance model fits "appending to parent data structures and keeping metadata elsewhere", and how to fit Zig's methods with a `self` parameter.

As built: `_class .generics` lists a base's operations; a class's same-named method is its implementation, entered when the class enters the type table, its signature checked at compile time; `methods.call(x, .name, args)` (static, inherited), `methods.base(self, P)`, `ref.call(r, .name, args)` and `methods.callOn(r, obj, B, .name, args)` (dynamic; an abstract operation with no implementation gives `error.NoMethod`), `methods.respondsTo`, `methods.implement` for classes defined at run time. Each class keeps its ancestors by depth, so `isA` is constant time. Dispatch walks up the chain with one hash lookup per class; there is no per-type cache yet (a cache written during calls would need locking, as steps run on several threads).

### Where Graven benefits from single inheritance

- **Shared base data at a fixed place.** Spaces are the family Graven defines itself: `Space`, extended by canvas, sketch, sheet, flow and plan. The base gives one ordered list, saving, the inspector and `isA`. This is data inheritance and needs no methods. The 23 item classes are roots.
- **Composites (zparades).** This is the one open-ended family: 12 types extend `Composite`, files can carry types an app doesn't know, and extensions will add more. `composite.setProp` shows the shape. The base does the shared work (keeping outside constraints, releasing and re-adopting members), and a `switch (kind)` does the per-type parts: whether new counts are valid, where the composite sits, and rebuilding it. Those three are the overridable operations.
- **Not inheritance:**
  - **Element and constraint kinds** are closed sets that need speed and contiguous storage, so they stay tagged unions.
  - **Per-space-kind UI behaviour** (about 148 `switch` on kind in the GUI) is the host's, and belongs to handlers looked up by class.
  - **Containers** became face designations.
  - **Transforms** apply across unrelated classes, so they are an interface.

### The model: type extension for data, generic functions for behaviour

- **Data follows Wirth's type extension (Oberon).** A derived class's part is appended to its base's, and type facts live in a descriptor outside the object. gom4z already works this way. Planned from Oberon: each type keeps its ancestors in an array indexed by depth, so `isA(T, B)` is `T.ancestors[B.depth] == B`, constant time.
- **Behaviour follows generic functions (Common Lisp's CLOS, Julia, Dylan).** An operation is an object of its own, not a slot in a class. Classes stay pure data, and each operation keeps a table of implementations keyed by `TypeId`. A call looks up the holder's type, falling back up the `extends` chain, and caches the result per type.
- **No per-object or per-class vtable.** Objects carry no type, so the `TypeId` the holder already has finds the implementation. This is the fat-pointer model of Rust's `dyn` and Go's interfaces.
- **Both directions stay open.** An extension can add a class implementing existing operations, or a new operation over existing classes (the expression problem). Run-time and Wasm classes register implementations by name, each checked by signature hash. A class with no implementation where one is needed is read-only, as already decided for unknown composites.
- **Static when possible.** When the type is known at compile time, the call resolves statically with no dispatch, as Julia specialises. Lookup happens only across the run-time boundary.
- **The same mechanism serves the host.** Graven's UI handlers by space class, and actions applying by class, use it too.
- **Multiple dispatch** (on two arguments, such as intersecting two kinds of curve) fits the model, but nothing needs it yet.

### With Zig's methods and `self`

```zig
pub const Composite = struct {
    pub const _class = .{ .scope = "zparades",
        .generics = .{ "validate", "placement", "build" } };
    construction: bool = false,
    // A method the base has is the default implementation.
    pub fn validate(self: *const Composite) bool { … }
    // One with no body anywhere is abstract: its signature is given.
    pub const build = fn (self: *Composite, s: *Sketch) anyerror!void;
};

pub const RegularPolygon = struct {
    pub const _class = .{ .scope = "zparades", .extends = Composite };
    sides: u32 = 0,
    pub fn validate(self: *const RegularPolygon) bool { return self.sides >= 3; }
    pub fn build(self: *RegularPolygon, s: *Sketch) anyerror!void { … }
};
```

- **Implementations are ordinary methods.** When a class enters the table, gom4z finds, for each generic its ancestors list, the class's method of that name. The receiver becomes the class's own part and the rest of the signature must match exactly, or it is a compile error at that method.
- **`self` is the class's own part,** as Zig expects. `gom.base(self, Composite)` reaches a base's fields, at a constant offset known at compile time (parts are root first), much like `@fieldParentPtr`.
- **Static calls stay plain Zig:** `poly.build(s)`.
- **Inherited methods.** Zig's `x.f()` only looks in `x`'s own struct. `gom.call(poly, .validate, .{})` finds the nearest implementation at compile time by the same rule dispatch uses.
- **Dynamic calls go through what holds the type:** `ref.call(.build, .{s})` on a `Ref(C)` or an `Obj`. The name is an enum literal checked at compile time against the generic's signature. Zig can't add declarations to a type (`@Struct` makes fields only), so `ref.build(s)` isn't possible.
- **The generics are listed in `_class`** because a declaration named `build` would clash with the base's own method.
- **`super`:** deferred. Nothing found needs an override to extend its base's version, because the base's shared work wraps the per-type parts.

### Compared with C++ vtables

- **Itanium ABI** (GCC and Clang): the object holds a vptr at offset 0, pointing to the table's address point. Before the address point come the offset-to-top and the RTTI pointer (and vcall/vbase offsets with virtual bases). After it come function pointers in declaration order: the root base's first, overrides replacing slots, a derived class's new ones appended, and two destructor entries. Multiple inheritance adds secondary tables and `this`-adjusting thunks.
- **MSVC** keeps RTTI at index -1, virtual bases in a separate vbtable, and one deleting destructor.
- **gom4z's single-inheritance table** amounts to Itanium's primary table, but is found from the holder's `TypeId` instead of from the object. A C++-facing class (OCCT's `Standard_Transient` objects, for example) could opt into a vptr at offset 0 for interop. That is not the default.

### Earlier proposals this replaces

- **Interface structs repeating every signature** as `fn (Obj, …)`: replaced by generics listed on the base, with signatures taken from its methods.
- **`vtableOf(I, C)` finding methods only on `C`:** implementations are now looked up along the `extends` chain.
- **Interface adapters limited to the receiver and two more parameters:** these become one adapter over the argument tuple (`@call`).

## Status and open questions

gom4z is its own repository, github.com/Mnemopyx/gom4z (MIT), and work happens on `main`. Graven and zparades depend on it by commit. Graven moves to a new gom4z commit at stable points, not after every change (Mnemopyx, 19 Dec).

**Built**, in order (the sections above give the details):

| Area | Commits |
| --- | --- |
| Type table, classes, parts, `Ref`, run-time classes, namespaces, walks, escape checks | moved from Graven `lib/core/typed` (19 Dec) |
| Run-time `sizeOf` / `alignOf` / `offsetOf` checked against Zig | 6066bb2 |
| Static type table, serialization, identity layer, references and the reverse index | e34bfb5, 951742c, d3dad37, 4f47da4 |
| Transactions; reactivity (steps, push-pull, effects, concurrent parts, deferred steps, idle settling, loops, iteration) | 19debc2, c065ae1, ae7b516, 43a2ce7, a58c573, 55e6240, f5dafae |
| Files carrying their type descriptors; binary files; shared type tables; files of a set | ba00cd6, 4b6920b, 6c48ed6, 751854c |
| What a reader does not know, kept and written back | 26 Dec |
| Units as types, interfaces over dimension exponents | cd4798b, 1a60dc0 |
| Classes a reader lacks; tagged unions defined at run time; values held out of line | 72e4636, 8728cd6, 4228730 |
| Objects carry no type (fat references) | 65b3187 |
| Functions: signatures, thunks, methods, interfaces, the calculator | d4ff78f, a599c6b |
| References by place; anonymous types named by place; fields by name; scoped classes | ec07b22, 3332ca5, d6bc1be, 3d6c635 |
| Reflection shaped like `@typeInfo` | 3d2114d |
| Debugging reactive state | e7d828a |
| Methods: operations on a base, same-named methods, dispatch by class; constant-time `isA` | 3c8324c (first use: zparades composites, `validate` / `placement` / `build`, zparades bea043e) |
| The table a constant; `TypeDef`, one way to put types together, and its builder | 28 Dec |
| Interfaces as types, said by classes and checked once; packed structs saved by their bits | 28 Dec |
| Classes stored as others; what an object holds given back when it is destroyed | 2 Jan |
| Events, queues and sources; a safepoint looks only at what is due | 2 Jan |

**Planned (not built):**

- Direction (Mnemopyx, 21 Dec): eventually zparades leans into the GOM, with its OCCT Zig API built on classes and reactivity. For now, gom4z work serves Graven's march to 1.0.
- Typed reactive access (`c.get(self, .level)`) and no allocation per recompute.
- Wasm thunks and trampolines, handle tables, per-class field imports, and imports checked for scope and type hash at instantiation.
- Interfaces in files’ own type descriptions, for classes a reader lacks.
- Functions and interfaces saved in files.
- A scripting language's bindings.
- A collector.

**Open:**

- Whether the reverse index is kept all the time or built when asked.
- Whether work on other threads reads snapshots or re-resolves IDs.
- Whether running the verifier after every action is affordable in debug builds.
- What happens to live objects of an extension's classes when that extension is unloaded.
- Whether a type hash covers only the layout, or also field names and notes.
- Whether inspection by scripts is ever scoped (a script from an untrusted project).
- Which scripting language comes first.
- Whether extension-owned objects live in Wasm linear memory or in host memory (the default).
- Whether `id_of` stays a base note or moves fully into the identity layer.
- Multiple dispatch: when, if ever, it is needed beyond single dispatch.

## Value files (built 2026-12-21)

One value with the objects it reaches, for what is saved outside an object tree (a host's action arguments, edits, layouts): `binary.writeValueFile(r, al, t, ptr, w, opts)` / `encodeValue`, read back with `readValueFile` / `decodeValue(T, …)`. The file is a tree file (flag 8) with no roots; the value follows the objects, under its type descriptor, and reads by name like an object's part. `serial.RefIds` (in `WriteOptions.refs` / `ReadOptions.refs`) lets the host write references to objects that outlive the file by ID (`idOf`; a reference is then `0xFFFFFFFF` and a u128) and find them again (`find(target class, id)`; without it they read as none); `shallow(class)` names classes always written so, described by name alone where only references reach them (no part in the type table), which keeps such files small. Graven uses it for history arguments, sheet edits, its recovery log and its views (21 Dec).

## Copies in memory (built 2026-12-23)

`Copier` (`src/copy.zig`) copies objects whole from one place in memory to another: `object(o)` for each wanted, `value(t, from, to)` for a value held in none, then `finish`. A copy is what writing the originals and reading them back would give, without the file: nothing shared with the originals (slices, lists and values held out of line are made again), references to the copies of what they referred to, `.unsaved` fields and those a file cannot hold at their defaults, `_saved` applied, a type with a form of its own put through it. It is for giving a thread objects of its own (Mnemopyx, 23 Dec: the event thread never shares with work that takes longer than a frame).

A value with nothing outside itself and nothing left out is its bytes, copied with the object it is in; which types those are is worked out from the type table once a copier, so only slices, references and the like are visited. Copying only reads the originals, so several threads may copy the same ones while none changes them.

## Stored objects (built 2027-01-02)

Mnemopyx, 2027-01-02: “Let's discuss allowing serialized objects to be the canonical storage version of runtime objects. They may be very similar, or there may be a transformation required. A fixed size array may be a terrible way to store elements that are undergoing edit.” Then: “I'm fine with the runtime class containing code to return the serializable object. It doesn't do the serialization. It just produces the object to be stored”; “the canonical storage representation is still a type in gom4z”; “the runtime version may call a helper provided by gom4z to fill in the pointer fields in the storage object.”

A class names the class it is stored as, `_class = .{ .stored = WireStored }`, and has two functions. Each makes its own class's part, as `src/copy.zig` shows:

- **`stored(self, to: *Storing) !WireStored`.** `to.ref(x)` and `to.refs(list)` are the references to what the objects are stored as. Text and lists the object holds may be given as they are; what has to be made is made in `to.al`.
- **`fromStored(s, from: *Loading) !Wire`.** `from.ref(Net, x)` is the reference to the `Net` stored as what `x` refers to. Lists are made in `from.al`, text in `from.data`.

A class without them is stored as it is.

- **References** have their address at once, and the object there is filled in later. So objects may refer to each other, and `fromStored` does not look into what it refers to.
- **The stored class** is in the type table like any other, with its own `_upgrade`, `.was` and the rest. Files name only stored classes, so a runtime class may change freely, and a program without it reads what is stored.
- **Inheritance** is kept: a class that extends one with a stored class has one too, which extends that. The compiler, or `Registry.define`, sees to it.
- **To save,** `Copier` with `.way = .store`, then write the copies. To load, read, then `.way = .load` (`.tracked` if they are a document's from then on). A copy with `.way = .same` is stored and loaded in memory. To write an object that is to be stored as another is `error.NotStored`.
- **What is not copied:** `Copier.about` is asked of each object referred to. It may be left as it is (one in another file, or written by its ID), or the reference be to nothing (an object that is gone).
- **IDs and what was kept of a newer file** go along with `Identity.copyFrom` and `Kept.copyFrom`.
- **`_deinit(self, al)`** of any class gives back what its part holds when an object is destroyed. Its growable lists are therefore made with the allocator its objects are. Text is not given back, and belongs in an arena (`Copier.data`).

A class of a newer program that extends a stored class, which the reader lacks, stays as it was stored when it is loaded.

## Links between scopes (built 2026-12-26)

Mnemopyx, 26 Dec: dependent views follow live work, at a rate set by "configurable signal filters between scopes in the react system"; "What's important is the filter interface, moreso than the implementation at this point." Proposal and trials: https://claude.ai/artifact/AXy5fYtgj3D3VXDoKxzpTj.

A scope is a set of objects with a `Context` of its own: a document, or a copy of it being tried. Inside one, signals run free. `src/links.zig` is what stands between two:

- **`Link`**, one for each receiver, does everything that is the same whatever the policy: holds what changed, merges it, asks the filter when polled, and counts. No thread, clock or timer: times are nanoseconds (`i64`) given by the caller, and `wake` says when to poll next.
- **`Filter`**, an interface of one function, `answer(Ask) Answer`, says only when: `.pass`, `.hold` (not yet), or `.batch` (not yet, commits too: they go as one). It keeps nothing, so it may be replaced at any time, and it can only delay. A kind is a class with its settings as fields and a line in `kinds`; a host's list may have more, an extension's functions among them.
- **What waits** is the receiver's choice, in code: `Newest`, the set of what changed ("For UI, losing intermediate updates is not a problem"), or `Every(Edit)`, each edit in order ("each individual edit should not be dropped"). A trial is no edit: an `Every` link has no way to hear of one.
- **What a link sees to, whatever the filter:** what is recorded waits no longer than `limit`; the end of a trial goes at once unless the filter batches; a trial given up that was never heard of is never heard of; a filter that fails holds nothing up.
- **`Statistics`**, optional, gives figures of a filter's own from the link's `Counts` (signals, merged, updates, time held, time the receiver took).

The tests run every kind, and four no one should write, through random work.

## Points, directions and transforms (built 2026-12-27)

Mnemopyx, 2026-12-27: "I'd like to bring transformation matrices into the GOM as types"; "2D and 3D matrices as types. I'm considering making matrix math part of GravenScript"; on general matrices, "Transforms are fine for now." In `src/transform.zig`:

- **`Point2`, `Point3`** are places: coordinates are `Length`s, each in the unit it was given in. **`Direction2`, `Direction3`** are numbers only. A transform moves a point (`t.apply(p)`) and only turns and scales a direction (`t.turn(d)`), so the two cannot be mixed up.
- **`Transform2`, `Transform3`** are affine maps, held as they are read: where each axis goes (`x`, `y`, `z`: the matrix's columns) and where the origin goes (`at`, a point). The move has units and the rest cannot. A plane in space with an origin and axes is a `Transform3` as it stands (`Transform3.frame(at, along, up)`).
- **`a.mul(b)` is `a * b`: `b` first, then `a`**, so `translate(60 mm, 0 mm) * rotate(30°)` turns, then moves. A language with operators writes it so.
- Made by `translate`, `rotate` (counter-clockwise; in space about an axis, right-handed), `scale`, `skew`; quarter turns are exact. `inverse` (null for one that flattens), `about(point)`, `det`, `rigid`, `valid`, `eql(b, tolerance)`.
- **Units:** a point comes out in the units of the transform's own move. Work over many points takes the numbers out once, in one unit (`numbers(mm)`: columns, then the move; in the plane the a b c d e f of SVG), and gives them back with `fromNumbers`.
- **One layout** for memory, files and scripts: extern structs of `f64` and `Length`, their fields named in the type table. A script's matrix will be the type a host stores.
- **A transform is a result.** Where an object was turned by a typed angle, keep the angle and make the matrix from it: a second turn then adds to the angle, and nothing drifts.

General matrices are not here.

## Type information that scripts read (built 2026-12-30)

Mnemopyx, 2026-12-29: "What we'd want is a typeInfo arena that may be shared between Zig and the Wasm runtime." `src/typeinfo.zig` writes the type table into one block of bytes with no pointers in it: a type is its `TypeId`'s number, text and lists are offsets from the start, so each reader may have the block at another address.

- **`Arena.sync`** adds what the registry has got since: Zig's types first, then those added at run time. An entry never changes and keeps its number. New ones are written first and counted last, so a reader on another thread never sees half of one. All of them are added, or, with no room, none.
- **`Told`** is what the registry can't say of a script's class: which fields lie in the script's memory and where, their units, and which are `$state`, `$prop` or `$derived` (for Zig's classes those come from the reactive layer).
- **What only Zig can use** (functions, default values, codecs) stays in the registry, by the same numbers.
- How the pages are shared, and kept from being written, is the host's: Castle does it for scripts.
