# 🦉 owo

> **Pack your entire codebase into a single Markdown file — fast.**

**owo** is a multithreaded CLI tool written in [Zig](https://ziglang.org/) that walks a directory tree and serialises every source file into one beautifully-formatted Markdown document.
It's the perfect companion for feeding a full codebase to an LLM (Claude, ChatGPT, Gemini, etc.) as a single context window.

---

## ✨ Features

| | |
|---|---|
| 🚀 **Parallel reads** | Thread pool (`-j` flag to tune) reads files concurrently |
| 🔢 **Deterministic output** | Paths are sorted before writing — diffs are clean |
| 🙈 **Git-aware** | Parses the root `.gitignore` automatically |
| 🔍 **Pattern filtering** | Custom pipe-separated ignore globs via `-I` |
| 📝 **Syntax highlighting** | Auto-detects 40+ file extensions for fenced code blocks |
| 🔵 **Binary-safe** | Non-UTF-8 files show `[Binary file: N bytes]` instead of garbage |
| 🦎 **Zero dependencies** | Pure Zig standard library — no external crates or packages |

---

## 🛠 Installation

### Pre-built binaries

Head to the [Releases](https://github.com/waterfallorg/owo/releases) page, download the binary for your platform, and place it somewhere on your `$PATH`.

```sh
# Linux / macOS example
curl -Lo owo https://github.com/waterfallorg/owo/releases/latest/download/owo-linux-x86_64
chmod +x owo
sudo mv owo /usr/local/bin/
```

### Build from source (requires Zig ≥ 0.14.0)

```sh
git clone https://github.com/waterfallorg/owo.git ~/Codes/Waterfall.Org/owo
cd ~/Codes/Waterfall.Org/owo
zig build -Doptimize=ReleaseFast
# Binary lands at ./zig-out/bin/owo
```

---

## 🚀 Usage

### Quickstart

```sh
# Dump current directory to context.md
owo -o context.md

# Specify a path
owo ./my-project -o context.md

# Use more threads and include hidden files
owo -j 16 -w -o full.md
```

### Advanced filtering

```sh
# Ignore vendor directories and all log files
owo -I "vendor|*.log|tmp" -o output.md

# Include dotfiles (e.g. .env.example, .github)
owo -w -o output.md
```

### All options

```
USAGE:
    owo [OPTIONS] [PATH]

FLAGS:
    -w, --with-dotfiles      Include hidden files and directories
    -h, --help               Print help information
    -V, --version            Print version information

OPTIONS:
    -I, --ignore <PATTERNS>  Pipe-separated glob patterns to ignore
                             [default: obj|bin|build|dist|.git|.env|.env.*]
    -o, --output <FILE>      Output file (required)
    -j, --jobs <N>           Parallel reader threads [default: CPU count]

ARGS:
    <PATH>                   Directory to traverse [default: .]
```

---

## 📄 Example output

```markdown
## File: `src/main.zig`
```zig
const std = @import("std");
// ...
```

## File: `build.zig`
```zig
const std = @import("std");
pub fn build(b: *std.Build) void { ... }
```
```

---

## 🏗 Architecture

```
src/
├── main.zig       — CLI arg parsing, thread-pool orchestration, output writing
├── walker.zig     — directory walk + multi-filter pipeline
└── gitignore.zig  — .gitignore parser and glob matcher
```

**Data flow:**

```
parseArgs()
    │
    ▼
walker.collectFiles()  ← applies: -I patterns, .gitignore, dotfile filter
    │  (sorted, deterministic)
    ▼
Thread.Pool ─── readFileWorker × N  (page_allocator, lock-free per-slot writes)
    │
    ▼
writeOutput()  ← sequential, ordered, single writer
    │
    ▼
output.md
```

No mutex is needed during file reading because each worker writes to its own pre-allocated result slot.

---

## 🤝 Contributing

Issues and pull requests are welcome on [GitHub](https://github.com/waterfallorg/owo).

**Organisation:** [Waterfall.Org](https://github.com/waterfallorg)  
**Local path:** `~/Codes/Waterfall.Org/owo`

---

## 📜 License

[Apache 2.0](./LICENSE)
