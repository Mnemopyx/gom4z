# Graven Object Model

Dec 19, 2026 · Mnemopyx

The Graven Object Model (GOM) is an opt-in run-time type system for Zig, with single inheritance, run-time extension and object-tree serialization. Its layout stays compatible with Zig’s own. It depends only on Zig’s standard library and is meant to become a library of its own; Graven is its first user.

## Purpose

Mnemopyx, 19 Dec: “A big motivating factor is runtime type extension for scripting and extensions loaded at runtime. Zig code should be able to call into extension code that meets its static typing requirements and extension code should be able to call out into Zig where permitted and compatible. A live scripting language should be able to inspect everything in the GOM.”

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
| object (instance) | a value whose header names its class; “object” is the usual noun |
| extends | a class’s single parent: its **base class**; the class is a **derived class** of it |
| part | a class’s own fields, laid out after its base class’s part |
| interface | a named set of operations (design only) |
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
| struct | fields |
| union | tag type (none: untagged), fields, and comptime-made functions reaching the active field |
| optional | child type, and a function reaching the payload |
| array | child type, length |
| pointer | child type, size (one, many, slice), const |
| ref | the class a typed reference (`Ref(C)`) points to: `C` or a class derived from it |
| class | base class, depth, its part’s struct type, the part’s offset |
| namespace | nothing: a scope for names (an extension’s) |
| opaque | size only (a function pointer, an opaque type) |

**Fields** record a name, a type, an offset (from `@offsetOf`) and notes. Notes record what the type alone can’t say. The base model has one note, `unsaved`: the field is never saved and is rebuilt on reading. The identity layer (under References) adds its own note, `id_of`, for a field that holds a stable ID naming an object of some class.

## Layout: run-time sizeOf, checked against Zig

Mnemopyx, 19 Dec: “With Zig `@sizeOf` a builtin, we can have a runtime `sizeOf()` and compare the two for native Zig types.” Built in gom4z 6066bb2.

- **The rules** (`src/layout.zig`). A type’s size and alignment are worked out from what it is made of, the way the Zig compiler lays it out. This covers integers, floats, enums, arrays (sentinels included), pointers and slices, optionals (a pointer or slice uses the null address; anything else gets a flag byte), structs from their field offsets, tagged unions (the tag goes before the payload when it is at least as aligned, after it otherwise), and classes (the header, then each part at its own alignment). Only the target’s constants come from the compiler: pointer size, the alignment of 64-bit and wider integers and floats, and the sizes of `f80` and `f128`.
- **At compile time.** Every native type the registry takes in passes `layout.check(T)`, which refuses to compile if the rules and `@sizeOf` / `@alignOf` disagree. A new target or a new Zig therefore shows up as a compile error, not as wrong offsets at run time. The checks pass on x86-64, aarch64, 32-bit x86 (where `u64` and `f64` align to 4), 32-bit ARM, RISC-V, PowerPC, Windows and wasm32.
- **At run time.** `Registry.sizeOf(t)`, `alignOf(t)` and `offsetOf(t, name)` work these out from the type table alone. `offsetOf` on a class counts from the object’s start, including its part’s offset. Types defined at run time have nothing else to go on. Debug builds compare each Zig type and class with `@sizeOf`, `@alignOf` and `layoutOf(C)` as it is taken in, and panic on any difference. `checkLayouts()` compares the whole table and counts the differences. The tests compare `sizeOf`, `alignOf` and `offsetOf` with the builtins for every kind of type.
- **Where the rules can’t say,** the size the type was given is kept: packed structs and unions (sized in bits), untagged unions in safe builds (they carry a hidden safety tag), opaque types and namespaces.

## Objects and memory

An object is one block. It starts with a header holding its `TypeId`, followed by one part per class from the root class down. Each part starts at its base class’s end, aligned to the part’s own alignment.

| Offset | Holds | Recorded where |
| --- | --- | --- |
| 0 | header: the type ID (in debug builds also its segment) | the object |
| root part’s offset | the root class’s fields | the root class’s type info |
| each class’s part offset | that class’s own fields | that class’s type info |
| end | padding to the class’s alignment | the class’s size |

**Objects are structs.** `layoutOf(C)` works out a class’s instance layout at compile time, by the same rule the registry uses.

- `Instance(C)` holds an object as a plain Zig value: in static memory, on the stack, or inside another struct. Its parts are reached at compile-time offsets with no lookup, and `bind` sets its type, which makes it a full object to the registry.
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
- **Static type table** (built, gom4z e34bfb5): `const S = Static(.{ Frame, Sketch, … })` lists a program’s tagged classes; it adds every class they extend, base classes first, and gives each a `TypeId` fixed at compile time (0, 1, … in `S.types` order). `S.register(&r, al)` puts them in an empty registry at those IDs; types defined later, at run time or from Zig, get the IDs after them. `S.id(T)` is a compile-time constant. `S.partAs(&r, T, obj)` reaches a part at its compile-time offset after one `isA` (a walk up the chain by index), with no hashing; it works the same on run-time classes extending a static one. `S.create(&r, al, T)` makes one. `Registry.partAs` (no static table) still does one hash lookup.

**At run time.** `defineClass` adds a class (an extension’s) from a field list, a part size and an alignment. It can derive from a Zig class or from another run-time class. A run-time class is listed, walked and saved the same way as a Zig class.

**Scoped names.** Classes and namespaces are named within a scope:

- An extension’s classes go in its own namespace, so two extensions can each have a `Bin`.
- `lookup(scope, name)` searches one scope. `resolve` searches outward from the innermost scope, like a compiler’s scope chain.
- `qualifiedName` gives the full path, such as `gridfinity.Bin`.

## Extending types

Base and primitive types may be extensible at compile time, before their layout is fixed. A type that is already compiled can’t be extended in place, because its size is fixed and compiled code depends on it (Mnemopyx, 19 Dec).

- **At run time, only classes are open.** A run-time extension can add a derived class, whose part goes after its base class’s. It can’t change an existing type or part. `defineClass` refuses a base that isn’t a class.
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

### Identity: a layer on top

Some things must name an object beyond its address, or beyond the run in which it lives. **Identity** is an optional layer for them, built on the base model and never required by it. Modern runtimes work the same way: the JVM, .NET and V8 hold direct pointers in their heaps, and give code outside stable handles (JNI global references, `GCHandle`, V8’s `Persistent`).

- **What it holds:** a table between objects and stable IDs (128 random bits, made once and never reused), with a lookup each way. The table sits beside the objects and is not in them. Headers and parts stay exactly as in the base model, and an object without an ID costs nothing.
- **Who gets an ID:** only an object that something outside the pointer graph has to name. The ID is given when that first happens, or declared for a class when every object of it will need one.
- **Its users:**
  - the action log and undo: a deleted object that comes back has a new address, so recorded actions name it by ID;
  - Wasm extensions, scripts and RPC/MCP clients: they can’t hold host pointers. Handles that last one session can be plain handle-table slots, and anything that must last longer is an ID;
  - outside references: links between files, exported output traced back to its source, merging and collaboration;
  - work on other threads that must find an object again after a safepoint.
- **Moves:** the table holds pointers, so it is rewritten with everything else at a safepoint, and IDs never change.
- **Saving:** a file written with this layer records the ID of each object that has one, beside the references by index. A file without IDs is still a complete object tree.
- **Fields that hold an ID:** a class may store an ID as a value, noted `id_of = C`. This belongs to the identity layer. A reference inside the graph should be a `Ref(C)`.
- **Built (gom4z d3dad37, `src/identity.zig`):** `Id` is an `enum(u128)` (`.none` = 0) with `generate(io)`, `hex` and `parse`, the same as Graven’s `core.Id`. An `Identity` table keeps two maps, object to ID and ID to object. Its operations: `assign` (an ID an action recorded, or one read from a file; a clash is refused with `IdTaken` or `HasId`), `give` (a new ID from `io` if the object has none), `idOf`, `find`, `forget` and `moved(old, new)` for a safepoint. A class tagged `_class = .{ .identified = true }`, and every class extending it, gets an ID in `Identity.create`, and `Identity.destroy` forgets it. `eachIdRef` resolves a part’s `id_of` fields through the table. Given a table, `serial.writeWith` and `serial.readWith` save each object’s ID with it and restore it. The base model is unchanged: `Header` holds no ID, and an object without one costs nothing.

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

- In builds with runtime safety, the header also records the object’s segment, a Segment (static, stack, heap, or gone; segmentOf(obj); Mnemopyx, 19 Dec: segment, not storage), and the registry keeps the live objects. Release builds keep the bare header and run no checks.
- **At a safepoint:** `verify()` flags any reference from a longer-lived object to a stack object, and from a stack object to one in a younger frame.
- **As a scope ends:** releasing a stack `Instance` (in a `defer`), or destroying an allocated object, flags every live object still referring to it, at the moment it goes.
- **Limits:** only the GOM’s own references are checked, not raw pointers. The younger-frame test assumes the stack grows downward, so it is a heuristic.

## Interfaces (design)

An interface is a named set of operations, and a class declares the interfaces it implements in its tag: `pub const _class = .{ .extends = Canvas, .implements = .{ Drawable } };`. Conformance is nominal: matching names never make a class implement an interface.

- **Queries:** the GOM answers two questions, “is this object of class C?” (`isA`) and “does its class implement interface I?”.
- **Dispatch:** each class implementing an interface gets a table of that interface’s operations, built at compile time for Zig classes and at definition for run-time ones.
- **Users:** systems that act on objects, such as a program’s commands, are users of the GOM, not part of it. Graven’s actions, for example, apply to whatever selection fits the classes and interfaces they declare.

## Extensions and scripting (design)

This is design only; none of it is built. It serves the [purpose](#purpose) above. Three things carry it: signatures in the type table, dispatch tables that work the same whatever implements them, and imports checked twice, for permission and for type.

**Signatures in the type table.** The table gains two new cases of Type:

- `function`: parameter types, a result type and an error set, each as a `TypeId`. Errors cross a boundary as values, never as traps or unwinding.
- `interface`: an ordered list of named operations, each with a signature.

A class also lists its **virtual operations**. Because inheritance is single, a derived class’s slots extend its base’s: slot *n* means the same operation all the way down the chain, as in C++ single inheritance. Every type also gets a **type hash** over its name, scope, field table and signatures. Two sides that name the same type compare hashes to know they agree on its layout.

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
- **Definitions:** a script can define classes and implement interfaces at run time (`defineClass`). Its implementations fill the tables with interpreter trampolines, so Zig can call script objects through `Dyn(I)` as well.
- Inspection covers the whole model, as Mnemopyx asked. Changes and calls out go through the same permission scopes as extensions. In Graven, changes go through actions, so that undo and saving see them.

**Safepoints and crossings.** A crossing into an extension or a script runs to completion before the model can be inspected or moved. Objects move only at safepoints, so handles and `Dyn` pointers held during a crossing stay valid. An extension or script that holds an object between calls keeps a handle, never an address. If the hold must outlast the session, it keeps an ID from the identity layer.

## Reactivity (design)

Fields noted `$state` in a class’s `_fields` are sources: a write to one is recorded, and every value derived from it through references is marked stale, then recomputed only when read, each result memoized and the spread stopped wherever a recomputed value comes out the same (Mnemopyx, 2026-12-19). This is the GOM’s side of the reactive runtime in [Reactive geometry and UI](https://claude.ai/artifact/RvihVjP214RcAkp12A7AmZ): the same runes, applied to objects’ fields rather than to a language’s cells. Design only: nothing here is built.

### Notes in the type table

| Note in `_fields` | Meaning | Rune |
| --- | --- | --- |
| `.@"$state"` (or `.{ .state = true }`) | A source. Written only by actions; each write bumps the object’s version and records which field changed. | `$state` |
| `.{ .derived = fn }` | A memoized value computed by `fn` from the object and what it reaches. Never saved (implies `.unsaved`). | `$derived` |
| `.{ .cutoff = fn }` | On a derived field: `within(old, new)` decides whether readers need marking. Default: byte equality. | cutoff predicate |
| `.{ .boundary = true }` | On a class: a change inside reaches the outside only through its derived fields’ results. | boundary |

The notes live in `Notes` beside `unsaved` and `id_of`, so the registry holds them for every type, Zig-defined or defined at run time by an extension. `$state` is spelt as a quoted identifier in Zig (`.@"$state"`) to match the runes; a plain `.state` is accepted too.

### The dependency chain

Dependencies come from the type table, not from tracking every read. A derived field depends on its own object’s `$state` fields and on the fields it reaches through `Ref(C)` references; the pointer maps (`eachRefSlot`) give those references statically, and the reverse index (`Uses`) turns them around, so a change at an object finds its dependents without a scan. Dynamic dependencies (a lookup by name, a sheet’s `INDIRECT`) are recorded as the derivation runs, as zliveval’s providers do today, and only those.

1. An action writes a `$state` field: the object’s version goes up and the field is marked changed.
2. Push: its own derived fields, then every object the reverse index lists as referring to it, are marked possibly stale, transitively, stopping at boundaries. Nothing is recomputed yet.
3. Pull: a reader (a frame, an export, a check) asks for a derived field. If it is stale, its inputs are brought up to date first, then it runs.
4. Early cutoff: a recomputed value equal to the memo (or `within` its cutoff) leaves its readers’ marks cleared without running them.

### Safepoints

Propagation happens at safepoints only, as the reverse index’s updates do. Within an action, writes are collected; at the action’s end (a safepoint) the push step runs once over everything written, so one action costs one propagation however many fields it touched. Derived values are pulled only between safepoints, so a reader never sees half an action. The memo table is keyed by (object, field) and holds the value and the versions of what it read; it is derived data, never saved, rebuilt by reading.

### Differences from Svelte’s runes

- No proxies: a `$state` field is a plain struct field, its change found by the type table, not by interception.
- Static dependencies where the types show them (references in the pointer maps); dynamic ones only for lookups.
- Effects that write state are not allowed: writers are actions, so undo and the saved action program stay whole.
- Cutoff predicates and boundaries, beyond identity, as in the proposal’s bounded propagation.

### What gom4z needs

| Piece | Where | Size |
| --- | --- | --- |
| `state`, `derived`, `cutoff`, `boundary` in `Notes`; read from `_fields` | `model.zig` | small |
| A version per object (a side table keyed by header, like identity, so the base header stays two words) | new `react.zig` | small |
| Change log per action: (object, field) written, closed at a safepoint | `react.zig` | small |
| Push marking over `Uses` plus each object’s own derived fields, stopping at boundaries | `react.zig` over `uses.zig` | medium |
| Memo table (object, field) → value, input versions; pull with early cutoff | `react.zig` | medium |
| Dynamic dependency recording while a derivation runs | `react.zig` | medium |
| A run-time derivation for an extension’s fields (a Wasm export as `fn`) | with Extensions and scripting | later |

Graven’s first use would be the space objects: a sheet’s computed cells and a sketch’s solved geometry are derived fields over `$state` inputs, which zliveval and the solver compute today outside the object model.

### Open questions

- Should zliveval’s graph become this mechanism (objects’ fields as its cells), or stay a separate engine that GOM derived fields call?
- Is a derived field a field in the part (memo stored in place) or only in the side table? In place is faster to read; a side table keeps parts the size of their Zig structs.
- Should `$state` be per field only, or may a whole class be marked so every field is a source?
- Are references the only dependency edges, or may an ID (`id_of`) count as one too, through the identity layer?

## Status and open questions

The code lives in Graven for now, in `lib/core/typed`, on Graven’s `ui-dev` branch. It depends only on `std`, so it can move to its own repository; no repository has been created yet.

| Commit | Built |
| --- | --- |
| 889d6b9 | first single-inheritance store (parts contiguous, size per type) |
| 13261de | type information: registry, kinds, fields and notes, classes, `Ref`, run-time classes, namespaces, walks |
| 241a54e | `layoutOf`, `Instance`: objects as plain structs |
| f9b9d0d | debug escape checks |
| a44d696 | `pub const class` tag; terms |

**What “identity is a layer” means for Graven** (design, nothing changed yet):

- **What Graven does today.** `core.Id` (`lib/core/id.zig`) is 128 random bits, made by the action that creates an object and recorded as that action’s argument. Model objects carry their `Id` as a field, and refer to each other by `Id`, resolved by lookup. Spaces, sheets, tracks, cell content and objects in a space all work this way, and so does the space list’s `Space` base class (`id: ObjectId`).
- **Where `core.Id` moves.** It becomes Graven’s use of the identity layer, not a field of the base model. Inside the model, references become `Ref(C)` pointers. The ID stays wherever something outside the graph names an object: recorded actions and undo, extension, MCP and script handles that last beyond a session, name links between files, and exports traced back to their source.
- **In practice most of Graven’s model objects keep an ID**, because actions name them. But the ID then sits in the identity table instead of in each object’s part, and nothing inside the model looks an object up by ID.
- **The “ID table” described earlier** (one table resolving every stable ID) is that identity layer, now kept apart from the base model.
- **Code to change, in order:**
  1. `id_of` moves out of the base `Notes` into the identity layer.
  2. `Space.id` leaves the base class.
  3. Model references move from `Id` to `Ref(C)`, one kind of object at a time.
  4. The native format writes references by index, plus an ID section for identified objects.

  Each step breaks the file format, which is allowed before 1.0.

**Not built:**

- a static compile-time type table, with compile-time `TypeId`s;
- serialization through the type table;
- serialization with references written by index, and a reverse index;
- the identity layer (its ID table and the saving of IDs);
- compile-time extension of value types;
- interfaces and their dispatch;
- function and interface cases of Type, signatures and type hashes;
- vtables, interface tables and `Dyn(I)`;
- Wasm trampolines, handle tables and per-class field imports;
- typed exports and imports, checked for scope and type at instantiation;
- a scripting language’s bindings and interpreter trampolines;
- a collector.

**Open:**

- Whether a reference field may point to any class, or only to classes it names.
- Whether the reverse index is kept all the time or built when asked.
- How objects of a missing extension’s class are kept: their bytes and field table written back unread.
- Whether scope follows containment alone, or also definitions.
- Whether work on other threads reads snapshots or re-resolves IDs.
- Whether running the verifier after every action is affordable in debug builds.
- The library’s eventual name (it keeps “Graven Object Model” for now).
- What happens to live objects of an extension’s classes when that extension is unloaded: keep them as opaque bytes plus their field table, or forbid unloading while objects exist.
- Whether a type hash covers only the layout, or also field names and notes, which would make a renamed field a breaking change at the boundary.
- Whether inspection by scripts is ever scoped, for example for a script from an untrusted project, or always covers the whole model.
- Which scripting language comes first: the AssemblyScript-like source discussed for Graven, or a small interpreter over the GOM directly.
- Whether extension-owned objects should instead live in Wasm linear memory (fast field access from Wasm, but host and scripts would then read them through the instance) rather than in host memory (the default above).
