# ============================================================================
#  Illuminate\View — the Blade template engine, in assembly (x86-64 port of
#  Blade.arm64.s; same symbols, data layout and behaviour).
#
#  Templates live in resources/views/*.blade.html. Expressions inside {{ }},
#  @if(...), @foreach(...) and @php are PHP, evaluated by
#  framework/View/Expression.x86_64.s; this file is the renderer and the
#  view-variable scope stack. Contract: framework/View/ENGINE.md
#
#    {{ expr }}  {!! expr !!}  {{-- comment --}}  @@ (literal @)  @{{ (literal {{)
#    @extends @section/@endsection/@show/@append/@overwrite @parent @yield
#    @hasSection @sectionMissing  @push @prepend @pushOnce @pushIf @stack
#    @include @includeIf @includeWhen @includeUnless @includeFirst @each
#    @fragment                                                  (layouts)
#    @if @elseif @else @endif  @unless  @isset  @empty  @env  @production
#    @switch @case @break @default @endswitch
#    @foreach @forelse/@empty @for @while  @break @continue  (optional condition)
#    @class @style @checked @selected @disabled @readonly @required @json @once
#    @php ... @endphp   @php(expr)   @verbatim ... @endverbatim
#
#  Directives are looked up in the table in framework/View/directives.s.
#  Control flow runs like the PHP Blade compiles to: conditionals jump
#  forward over untaken branches, loops and @switch live on a control stack
#  (_ctl_stack) and their closing directive jumps back to the body.
# ============================================================================
.include "laravel.inc"

.equ MAX_CAP, 64                    # open @section/@push captures

# the directive just parsed by _dir_parse: _dir_tok, DT_* in view.inc

# control stack entry (a running loop or @switch)
.equ CT_KIND,  0                    # CT_FOREACH / CT_FOR / CT_WHILE / CT_SWITCH
.equ CT_BODY,  8                    # first byte of the body
.equ CT_CLOSE, 16                   # the directive that ends one pass of the body
.equ CT_AFTER, 24                   # where execution continues after the construct
.equ CT_P1,    32                   # foreach: key target; for/while: condition
.equ CT_L1,    40
.equ CT_P2,    48                   # foreach: value target; for: step
.equ CT_L2,    56
.equ CT_COLL,  64                   # foreach: the collection (slot)
.equ CT_LOOP,  88                   # foreach: LOOP*
.equ CT_INDEX, 96                   # iteration number
.equ CT_EMPTY, 104                  # forelse: start of the @empty branch, or 0
.equ CT_SIZE,  112
.equ CT_FOREACH, 1
.equ CT_FOR,     2
.equ CT_WHILE,   3
.equ CT_SWITCH,  4
.equ MAX_CTL,    64
.equ MAX_ITER,   1000000            # runaway-loop guard

# loaded view files (a per-request cache)
.equ VF_HASH, 0                     # FNV-1a of the path
.equ VF_PTR,  8
.equ VF_LEN,  16
.equ VF_SIZE, 24
.equ MAX_FILES, 128
.equ MAX_ONCE, 128

BSS _view_vars, MAX_VARS*VAR_SIZE, 4
BSS _ctl_stack, MAX_CTL*CT_SIZE, 4
BSS _view_files, MAX_FILES*VF_SIZE, 3
BSS _once_keys, MAX_ONCE*16, 3
BSS _cap_stack, MAX_CAP*24, 3

SECTION_DATA
.p2align 3
.globl _view_var_count, _view_frame_base, _current_loop, _view_shared_count
.globl _dir_tok, _last_tag_end
_view_var_count:  .quad 0
_view_frame_base: .quad 0           # first variable of the current frame
_current_loop:    .quad 0           # LOOP* of the innermost running @foreach
_view_depth:      .quad 0
_sections_arr:    .quad 0           # ARR: section name => content
_pushes_arr:      .quad 0           # ARR: stack name => ARR(render count => content)
_prepends_arr:    .quad 0
_cap_top:         .quad 0           # entries in _cap_stack
_render_count:    .quad 0           # views being rendered (Factory::$renderCount)
_pending_ext:     .quad 0, 0        # the running view's @extends(...) arguments
_last_tag_end:    .quad 0           # end of the last directive/echo rendered
_view_shared_count: .quad 0         # variables below this are View::share()d
_view_iso_base:   .quad 0           # first variable of an isolated frame, or 0
_view_path_buf:   .space 512
_view_root:       .quad 0           # view directory (VIEW_PATH or resources/views)
_view_root_len:   .quad 0
_var_overflow:    .space SLOT_SIZE  # scratch slot once MAX_VARS is exhausted
_dir_tok:         .space DT_SIZE
_ctl_top:         .quad 0           # entries in _ctl_stack
_ctl_base:        .quad 0           # first entry owned by the running _render
_view_file_count: .quad 0
_once_count:      .quad 0

# starts-with test at the render cursor (rbx .. r12)
.macro AT lit, target
    mov rdi, rbx
    mov rsi, r12
    sub rsi, rbx
    LSTR rdx, "\lit"
    call _slice_starts_cstr
    test rax, rax
    jnz \target
.endm

# _val_truthy of the value in (rax, rdx, rcx)
.macro TRUTHY
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _val_truthy
.endm

# _val_to_str of the value in (rax, rdx, rcx) => (rax, rdx)
.macro TOSTR
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _val_to_str
.endm

# ---------------------------------------------------------------------------
#  View data — the scope stack, and view('x')->with('key', $value)
# ---------------------------------------------------------------------------
FN _view_reset
    xor eax, eax
    STG rax, _comp_top
    STG rax, _comp_cur_top
    STG rax, _view_var_count
    STG rax, _view_frame_base
    STG rax, _current_loop
    STG rax, _view_depth
    STG rax, _sections_arr
    STG rax, _pushes_arr
    STG rax, _prepends_arr
    STG rax, _cap_top
    STG rax, _render_count
    STG rax, _last_tag_end
    STG rax, _view_shared_count
    STG rax, _view_iso_base
    STG rax, _pending_ext
    STG rax, _pending_ext+8
    STG rax, _ctl_top
    STG rax, _ctl_base
    STG rax, _view_file_count
    STG rax, _once_count
    jmp _lang_reset                 # the translator's per-request cache

# slot _var_find(name_ptr, name_len) — newest binding of the name, or 0.
# Below an isolated frame (@each, components) only shared variables show.
FN _var_find
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    LDG r13, _view_var_count
    LA r14, _view_vars
    LDG rax, _view_iso_base
    mov [rsp], rax
    LDG rax, _view_shared_count
    mov [rsp + 8], rax
1:  test r13, r13
    jz 8f
    mov rax, [rsp]
    test rax, rax
    jz 2f
    cmp r13, rax
    jne 2f
    mov rcx, [rsp + 8]                  # jump down to the shared variables
    cmp rcx, rax
    cmovb rax, rcx
    mov r13, rax
    mov qword ptr [rsp], 0
    test r13, r13
    jz 8f
2:  dec r13
    imul r15, r13, VAR_SIZE
    add r15, r14
    cmp qword ptr [r15 + VAR_NLEN], r12
    jne 1b
    mov rdi, [r15 + VAR_NAME]
    mov rsi, rbx
    mov rdx, r12
    call _mem_eq
    test rax, rax
    jz 1b
    lea rax, [r15 + VAR_SLOT]
    LEAVE
8:  xor eax, eax
    LEAVE

# slot _var_slot(name_ptr, name_len) — the binding in the current frame,
# created if absent. A new binding starts as a copy of the same name from an
# outer frame (PHP passes an include its parent's variables by value), else null.
FN _var_slot
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    LDG r13, _view_var_count
    LA r14, _view_vars
1:  LDG rax, _view_frame_base
    cmp r13, rax
    jbe 5f
    dec r13
    imul r15, r13, VAR_SIZE
    add r15, r14
    cmp qword ptr [r15 + VAR_NLEN], r12
    jne 1b
    mov rdi, [r15 + VAR_NAME]
    mov rsi, rbx
    mov rdx, r12
    call _mem_eq
    test rax, rax
    jz 1b
    lea rax, [r15 + VAR_SLOT]
    LEAVE
5:  mov rdi, rbx                        # outer binding to copy from?
    mov rsi, r12
    call _var_find
    mov [rsp], rax
    LDG r13, _view_var_count
    cmp r13, MAX_VARS
    jae 9f
    imul r15, r13, VAR_SIZE
    add r15, r14
    mov [r15 + VAR_NAME], rbx
    mov [r15 + VAR_NLEN], r12
    xor eax, eax
    mov [r15 + VAR_SLOT], rax
    mov [r15 + VAR_SLOT + 8], rax
    mov [r15 + VAR_SLOT + 16], rax
    mov rcx, [rsp]
    test rcx, rcx
    jz 6f
    mov rax, [rcx]
    mov rdx, [rcx + 8]
    mov rsi, [rcx + 16]
    mov [r15 + VAR_SLOT], rax
    mov [r15 + VAR_SLOT + 8], rdx
    mov [r15 + VAR_SLOT + 16], rsi
    cmp rax, V_ARRAY                    # a copy: neither holder owns it now
    jne 6f
    mov qword ptr [rdx + ARR_OWNER], 0
6:  inc r13
    STG r13, _view_var_count
    lea rax, [r15 + VAR_SLOT]
    LEAVE
9:  LA rax, _var_overflow
    xor ecx, ecx
    mov [rax], rcx
    mov [rax + 8], rcx
    mov [rax + 16], rcx
    LEAVE

# saved _view_frame_push() — open a frame (include, component)
FN _view_frame_push
    LDG rax, _view_frame_base
    LDG rcx, _view_var_count
    STG rcx, _view_frame_base
    ret

# void _view_frame_pop(saved) — drop the frame's variables
FN _view_frame_pop
    LDG rcx, _view_frame_base
    STG rcx, _view_var_count
    STG rdi, _view_frame_base
    ret

# (saved, saved_iso) _view_frame_push_isolated() — a frame that sees only
# the shared variables of the frames below (@each items, components)
FN _view_frame_push_isolated
    LDG rax, _view_frame_base
    LDG rdx, _view_iso_base
    LDG rcx, _view_var_count
    STG rcx, _view_frame_base
    STG rcx, _view_iso_base
    ret

# void _view_frame_pop_isolated(saved, saved_iso)
FN _view_frame_pop_isolated
    LDG rcx, _view_frame_base
    STG rcx, _view_var_count
    STG rdi, _view_frame_base
    STG rsi, _view_iso_base
    ret

# void _view_share_mark() — the variables bound so far are View::share()d:
# isolated frames still see them. Call after binding the shared data.
FN _view_share_mark
    LDG rcx, _view_var_count
    STG rcx, _view_shared_count
    ret

# void _view_with_value(name_cstr, t, a, b) — bind in the current frame
FN _view_with_value
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    call _str_len
    mov rsi, rax
    mov rdi, rbx
    call _var_slot
    mov [rax], r12
    mov [rax + 8], r13
    mov [rax + 16], r14
    cmp r12, V_ARRAY
    jne 1f
    mov qword ptr [r13 + ARR_OWNER], 0
1:  LEAVE

# _view_with(name_cstr, ptr, len) — a string
FN _view_with
    mov rcx, rdx
    mov rdx, rsi
    mov esi, V_STR
    jmp _view_with_value

# _view_with_cstr(name_cstr, cstr)
FN _view_with_cstr
    xor edx, edx
    test rsi, rsi
    jz 2f
1:  cmp byte ptr [rsi + rdx], 0
    je 2f
    inc rdx
    jmp 1b
2:  jmp _view_with

# _view_with_collection(name_cstr, collection) — a model table
FN _view_with_collection
    mov rdx, rsi
    mov esi, V_TABLE
    xor ecx, ecx
    jmp _view_with_value

# _view_with_row(name_cstr, collection, row)
FN _view_with_row
    mov rcx, rdx
    mov rdx, rsi
    mov esi, V_ROW
    jmp _view_with_value

# _view_with_int(name_cstr, n) / _view_with_uint — an int
FN _view_with_uint
    jmp _view_with_int
FN _view_with_int
    mov rdx, rsi
    mov esi, V_INT
    xor ecx, ecx
    jmp _view_with_value

# _view_with_bool(name_cstr, b)
FN _view_with_bool
    xor edx, edx
    test rsi, rsi
    setne dl
    mov esi, V_BOOL
    xor ecx, ecx
    jmp _view_with_value

# ---------------------------------------------------------------------------
#  View files — "posts.show" => resources/views/posts/show.blade.html
# ---------------------------------------------------------------------------
# cstr _view_path(name_ptr, name_len) — "<root>/posts/show.blade.html".
# The root is VIEW_PATH (env or .env) when set, else resources/views.
# A name that does not fit yields "", which no file matches.
FN _view_path
    ENTER
    mov rbx, rdi
    mov r12, rsi
    LDG rax, _view_root
    test rax, rax
    jnz 1f
    LSTR rdi, "VIEW_PATH"
    call _env
    test rax, rax
    jnz 0f
    LSTR rax, "resources/views"
    mov edx, 15
0:  STG rax, _view_root
    STG rdx, _view_root_len
1:  LA r13, _view_path_buf
    mov byte ptr [r13], 0
    cmp r12, 200
    ja 9f
    LDG rdx, _view_root_len
    cmp rdx, 256
    ja 9f
    mov rdi, r13
    LDG rsi, _view_root
    call _mem_copy
    cmp rax, r13
    je 2f
    cmp byte ptr [rax - 1], 47
    je 2f
    mov byte ptr [rax], 47              # root + '/'
    inc rax
2:  test r12, r12
    jz 5f
    movzx ecx, byte ptr [rbx]
    inc rbx
    dec r12
    cmp ecx, 46                         # '.' -> '/'
    jne 4f
    mov ecx, 47
4:  mov [rax], cl
    inc rax
    jmp 2b
5:  mov rdi, rax
    LSTR rsi, ".blade.html"
    call _buf_cstr
    mov byte ptr [rax], 0
9:  mov rax, r13
    LEAVE

FN _view_exists
    sub rsp, 8
    call _view_path
    mov rdi, rax
    call _file_exists
    add rsp, 8
    ret

# (ptr, len) _view_load(name_ptr, name_len) — the file's bytes, ptr = 0 if
# missing. Files are cached per request, so a view included in a loop is read
# once and keeps one address (which @once keys on).
FN _view_load
    ENTER
    call _view_path
    mov r13, rax
    mov r14, 0xcbf29ce484222325         # FNV-1a 64 of the path
    mov r15, 0x100000001b3
1:  movzx ecx, byte ptr [rax]
    inc rax
    test ecx, ecx
    jz 2f
    xor r14, rcx
    imul r14, r15
    jmp 1b
2:  LA rbx, _view_files
    LDG r12, _view_file_count
    xor ecx, ecx
3:  cmp rcx, r12
    jae 5f
    cmp [rbx + VF_HASH], r14
    jne 4f
    mov rax, [rbx + VF_PTR]
    mov rdx, [rbx + VF_LEN]
    LEAVE
4:  add rbx, VF_SIZE
    inc rcx
    jmp 3b
5:  mov rdi, r13
    call _file_read
    test rax, rax
    jz 9f
    cmp r12, MAX_FILES
    jae 9f
    mov [rbx + VF_HASH], r14
    mov [rbx + VF_PTR], rax
    mov [rbx + VF_LEN], rdx
    inc r12
    STG r12, _view_file_count
9:  LEAVE

# (hash, start) _view_file_of(ptr) — the loaded view file containing ptr,
# or (0, 0)
FN _view_file_of
    LA rcx, _view_files
    LDG r8, _view_file_count
1:  test r8, r8
    jz 8f
    mov r9, [rcx + VF_PTR]
    mov r10, [rcx + VF_LEN]
    cmp rdi, r9
    jb 2f
    add r10, r9
    cmp rdi, r10
    jae 2f
    mov rax, [rcx + VF_HASH]
    mov rdx, r9
    ret
2:  add rcx, VF_SIZE
    dec r8
    jmp 1b
8:  xor eax, eax
    xor edx, edx
    ret

# ---------------------------------------------------------------------------
#  Output capture — ob_start() / ob_get_clean() over the response body, for
#  @section and @push blocks (_cap_stack: name ptr, name len, start offset)
# ---------------------------------------------------------------------------
# (ptr, len) _capture_from(start) — cut what was written since offset start
# into an arena string
FN _capture_from
    ENTER
    mov rbx, rdi
    LDG r12, _res_len
    cmp r12, rbx
    jb 8f
    LA rdi, _res_body
    add rdi, rbx
    mov rsi, r12
    sub rsi, rbx
    call _arena_dup
    STG rbx, _res_len
    LEAVE
8:  xor eax, eax
    xor edx, edx
    LEAVE

# void _cap_begin(name_ptr, name_len) — start capturing a block
FN _cap_begin
    LDG rax, _cap_top
    cmp rax, MAX_CAP
    jae 9f
    LA rcx, _cap_stack
    imul rdx, rax, 24
    add rcx, rdx
    mov [rcx], rdi
    mov [rcx + 8], rsi
    LDG rdx, _res_len
    mov [rcx + 16], rdx
    inc rax
    STG rax, _cap_top
9:  ret

# (name_ptr, name_len, content_ptr, content_len) _cap_end() — finish the
# innermost capture; name_ptr = 0 when none is open. Returns rax, rdx, rcx, r8.
FN _cap_end
    ENTER
    LDG rax, _cap_top
    test rax, rax
    jz 8f
    dec rax
    STG rax, _cap_top
    LA rcx, _cap_stack
    imul rdx, rax, 24
    add rcx, rdx
    mov rbx, [rcx]
    mov r12, [rcx + 8]
    mov rdi, [rcx + 16]
    call _capture_from
    mov rcx, rax
    mov r8, rdx
    mov rax, rbx
    mov rdx, r12
    LEAVE
8:  xor eax, eax
    xor edx, edx
    xor ecx, ecx
    xor r8d, r8d
    LEAVE

# (ptr, len) _str_replace_all(hay, hay_len, needle, needle_len, rep, rep_len)
# — str_replace() into the arena; the input itself when nothing matches
FN _str_replace_all
    ENTER 48
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov [rsp], r8                       # rep
    mov [rsp + 8], r9                   # rep_len
    test r14, r14
    jz 9f
    mov qword ptr [rsp + 16], 0         # matches
    xor r15d, r15d                      # offset
1:  lea rdi, [rbx + r15]
    mov rsi, r12
    sub rsi, r15
    mov rdx, r13
    mov rcx, r14
    call _mem_find
    test rax, rax
    js 2f
    inc qword ptr [rsp + 16]
    add r15, rax
    add r15, r14
    jmp 1b
2:  mov rax, [rsp + 16]
    test rax, rax
    jz 9f
    mov rcx, [rsp + 8]
    sub rcx, r14
    imul rax, rcx
    add rax, r12                        # result length
    mov [rsp + 24], rax
    lea rdi, [rax + 1]
    call _arena_alloc
    test rax, rax
    jz 9f
    mov [rsp + 32], rax
    mov [rsp + 16], rax                 # write cursor
    xor r15d, r15d
3:  lea rdi, [rbx + r15]
    mov rsi, r12
    sub rsi, r15
    mov rdx, r13
    mov rcx, r14
    call _mem_find
    test rax, rax
    js 4f
    mov rdx, rax
    lea rsi, [rbx + r15]
    add r15, rax
    add r15, r14
    mov rdi, [rsp + 16]
    call _mem_copy
    mov rdi, rax
    mov rsi, [rsp]
    mov rdx, [rsp + 8]
    call _mem_copy
    mov [rsp + 16], rax
    jmp 3b
4:  mov rdi, [rsp + 16]
    lea rsi, [rbx + r15]
    mov rdx, r12
    sub rdx, r15
    call _mem_copy
    mov rax, [rsp + 32]
    mov rdx, [rsp + 24]
    LEAVE
9:  mov rax, rbx
    mov rdx, r12
    LEAVE

# ---------------------------------------------------------------------------
#  Sections — Factory::$sections: name => rendered content. The child view
#  renders first, so its sections exist when the layout's @section/@show
#  runs; @parent leaves a placeholder that the parent's content replaces.
# ---------------------------------------------------------------------------
# slot* _section_slot(name_ptr, name_len, create) — 0 when absent
FN _section_slot
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    LDG r14, _sections_arr
    test r14, r14
    jnz 1f
    test r13, r13
    jz 8f
    mov edi, 8
    call _arr_new
    test rax, rax
    jz 8f
    mov r14, rax
    STG r14, _sections_arr
1:  mov rdi, r14
    mov esi, V_STR
    mov rdx, rbx
    mov rcx, r12
    test r13, r13
    jz 2f
    call _arr_slot
    LEAVE
2:  call _arr_find
    LEAVE
8:  xor eax, eax
    LEAVE

# (ptr, len) _parent_placeholder(name_ptr, name_len) —
# "##parent-placeholder-<name>##" (Blade uses sha1(name))
FN _parent_placeholder
    ENTER
    mov rbx, rdi
    mov r12, rsi
    lea rdi, [rsi + 24]
    call _arena_alloc
    test rax, rax
    jz 8f
    mov r13, rax
    mov rdi, rax
    LSTR rsi, "##parent-placeholder-"
    call _buf_cstr
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    call _mem_copy
    mov byte ptr [rax], 35
    mov byte ptr [rax + 1], 35
    add rax, 2
    sub rax, r13
    mov rdx, rax
    mov rax, r13
    LEAVE
8:  xor eax, eax
    xor edx, edx
    LEAVE

# void _section_extend(name_ptr, name_len, content_ptr, content_len) —
# extendSection(): a section defined before keeps its content, with our
# content standing in for its @parent
FN _section_extend
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov edx, 1
    call _section_slot
    test rax, rax
    jz 9f
    mov r15, rax
    cmp qword ptr [r15], V_STR
    jne 5f
    mov rdi, rbx
    mov rsi, r12
    call _parent_placeholder
    mov rcx, rdx
    mov rdx, rax
    mov rdi, [r15 + 8]
    mov rsi, [r15 + 16]
    mov r8, r13
    mov r9, r14
    call _str_replace_all
    mov r13, rax
    mov r14, rdx
5:  mov qword ptr [r15], V_STR
    mov [r15 + 8], r13
    mov [r15 + 16], r14
9:  LEAVE

# void _section_set(name_ptr, name_len, content_ptr, content_len, append) —
# @overwrite (replace) / @append (concatenate)
FN _section_set
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov [rsp], r8
    mov edx, 1
    call _section_slot
    test rax, rax
    jz 9f
    mov r15, rax
    cmp qword ptr [rsp], 0
    je 5f
    cmp qword ptr [r15], V_STR
    jne 5f
    mov rdi, [r15]
    mov rsi, [r15 + 8]
    mov rdx, [r15 + 16]
    mov ecx, V_STR
    mov r8, r13
    mov r9, r14
    call _val_concat
    mov r13, rdx
    mov r14, rcx
5:  mov qword ptr [r15], V_STR
    mov [r15 + 8], r13
    mov [r15 + 16], r14
9:  LEAVE

# (ptr, len, found) _section_yield(name_ptr, name_len) — yieldContent():
# the content without its @parent placeholder ("@@parent" reads "@parent")
FN _section_yield
    ENTER
    mov rbx, rdi
    mov r12, rsi
    xor edx, edx
    call _section_slot
    test rax, rax
    jz 8f
    cmp qword ptr [rax], V_STR
    jne 8f
    mov rdi, [rax + 8]
    mov rsi, [rax + 16]
    LSTR rdx, "@@parent"
    mov ecx, 8
    LSTR r8, "--parent--holder--"
    mov r9d, 18
    call _str_replace_all
    mov r13, rax
    mov r14, rdx
    mov rdi, rbx
    mov rsi, r12
    call _parent_placeholder
    mov rcx, rdx
    mov rdx, rax
    mov rdi, r13
    mov rsi, r14
    xor r8d, r8d
    xor r9d, r9d
    call _str_replace_all
    mov rdi, rax
    mov rsi, rdx
    LSTR rdx, "--parent--holder--"
    mov ecx, 18
    LSTR r8, "@parent"
    mov r9d, 7
    call _str_replace_all
    mov ecx, 1
    LEAVE
8:  xor eax, eax
    xor edx, edx
    xor ecx, ecx
    LEAVE

# ---------------------------------------------------------------------------
#  Stacks — Factory::$pushes / $prepends: stack name => ARR(render count =>
#  content). @stack prints the prepends (newest render first), then pushes.
# ---------------------------------------------------------------------------
# void _stack_extend(name_ptr, name_len, content_ptr, content_len, prepend)
FN _stack_extend
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov [rsp], r8
    LA r15, _pushes_arr
    test r8, r8
    jz 1f
    LA r15, _prepends_arr
1:  mov rdi, [r15]
    test rdi, rdi
    jnz 2f
    mov edi, 4
    call _arr_new
    test rax, rax
    jz 9f
    mov [r15], rax
    mov rdi, rax
2:  mov esi, V_STR
    mov rdx, rbx
    mov rcx, r12
    call _arr_slot
    test rax, rax
    jz 9f
    mov r15, rax
    cmp qword ptr [r15], V_ARRAY
    je 3f
    mov edi, 4
    call _arr_new
    test rax, rax
    jz 9f
    mov qword ptr [r15], V_ARRAY
    mov [r15 + 8], rax
    mov qword ptr [r15 + 16], 0
3:  mov rdi, [r15 + 8]
    mov esi, V_INT
    LDG rdx, _render_count
    xor ecx, ecx
    call _arr_slot
    test rax, rax
    jz 9f
    mov r15, rax
    cmp qword ptr [r15], V_STR
    jne 6f
    cmp qword ptr [rsp], 0
    je 4f
    mov edi, V_STR                      # prepend: new . old
    mov rsi, r13
    mov rdx, r14
    mov rcx, [r15]
    mov r8, [r15 + 8]
    mov r9, [r15 + 16]
    jmp 5f
4:  mov rdi, [r15]                      # push: old . new
    mov rsi, [r15 + 8]
    mov rdx, [r15 + 16]
    mov ecx, V_STR
    mov r8, r13
    mov r9, r14
5:  call _val_concat
    mov r13, rdx
    mov r14, rcx
6:  mov qword ptr [r15], V_STR
    mov [r15 + 8], r13
    mov [r15 + 16], r14
9:  LEAVE

# bool _stack_yield(name_ptr, name_len) — yieldPushContent(): echo the
# stack; false when nothing was ever pushed or prepended to it
FN _stack_yield
    ENTER
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d
    LDG rdi, _prepends_arr
    test rdi, rdi
    jz 3f
    mov esi, V_STR
    mov rdx, rbx
    mov rcx, r12
    call _arr_find
    test rax, rax
    jz 3f
    cmp qword ptr [rax], V_ARRAY
    jne 3f
    mov r13d, 1
    mov r14, [rax + 8]
    mov r15, [r14 + ARR_COUNT]
1:  test r15, r15                       # array_reverse()
    jz 3f
    dec r15
    imul rax, r15, ENT_SIZE
    add rax, [r14 + ARR_ENTRIES]
    mov rdi, [rax + ENT_VAL + SLOT_A]
    mov rsi, [rax + ENT_VAL + SLOT_B]
    call _echo
    jmp 1b
3:  LDG rdi, _pushes_arr
    test rdi, rdi
    jz 6f
    mov esi, V_STR
    mov rdx, rbx
    mov rcx, r12
    call _arr_find
    test rax, rax
    jz 6f
    cmp qword ptr [rax], V_ARRAY
    jne 6f
    mov r13d, 1
    mov r14, [rax + 8]
    xor r15d, r15d
4:  cmp r15, [r14 + ARR_COUNT]
    jae 6f
    imul rax, r15, ENT_SIZE
    add rax, [r14 + ARR_ENTRIES]
    mov rdi, [rax + ENT_VAL + SLOT_A]
    mov rsi, [rax + ENT_VAL + SLOT_B]
    call _echo
    inc r15
    jmp 4b
6:  mov rax, r13
    LEAVE

# ---------------------------------------------------------------------------
#  @once / @pushOnce keys — Blade gives each compiled occurrence a UUID; we
#  key on (view file hash, offset), or on an explicit id
# ---------------------------------------------------------------------------
# bool _once_mark(k1, k2) — true the first time the key is seen
FN _once_mark
    LA r8, _once_keys
    LDG r9, _once_count
    xor r10d, r10d
1:  cmp r10, r9
    jae 4f
    cmp [r8], rdi
    jne 2f
    cmp [r8 + 8], rsi
    je 5f
2:  add r8, 16
    inc r10
    jmp 1b
4:  cmp r9, MAX_ONCE
    jae 41f
    mov [r8], rdi
    mov [r8 + 8], rsi
    inc r9
    STG r9, _once_count
41: mov eax, 1
    ret
5:  xor eax, eax
    ret

# bool _once_first_at(at) — for the directive occurrence at `at`
FN _once_first_at
    ENTER
    mov rbx, rdi
    call _view_file_of
    mov rdi, rax
    mov rsi, rbx
    sub rsi, rdx
    call _once_mark
    LEAVE

# bool _once_first_id(ptr, len) — for an explicit id
FN _once_first_id
    ENTER
    call _fnv
    mov rdi, rax
    mov rsi, -1
    call _once_mark
    LEAVE

# hash _fnv(ptr, len) — FNV-1a 64
FN _fnv
    mov rax, 0xcbf29ce484222325
    mov rcx, 0x100000001b3
1:  test rsi, rsi
    jz 2f
    movzx edx, byte ptr [rdi]
    inc rdi
    xor rax, rdx
    imul rax, rcx
    dec rsi
    jmp 1b
2:  ret

# ---------------------------------------------------------------------------
#  view('name') — View::render(): render the file; a view that used
#  @extends then renders its layout at the end (Blade's compiled footer)
# ---------------------------------------------------------------------------
FN _view
    ENTER
    mov rbx, rdi
    xor eax, eax
    STG rax, _sections_arr              # Factory::flushState()
    STG rax, _pushes_arr
    STG rax, _prepends_arr
    STG rax, _cap_top
    STG rax, _once_count
    STG rax, _render_count
    STG rax, _comp_top
    STG rax, _comp_cur_top
    STG rax, _pending_ext
    STG rax, _pending_ext+8
    call _str_len
    mov r12, rax
    mov rdi, rbx
    mov rsi, rax
    call _view_load
    test rax, rax
    jz 8f
    mov rdi, rax
    mov rsi, rdx
    call _render_file
    LEAVE
8:  mov rdi, rbx
    mov rsi, r12
    call _view_not_found
    LEAVE

# void _view_not_found(name_ptr, name_len) — 500 "View [name] not found."
FN _view_not_found
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov edi, 500
    call _response_status
    LSTR rdi, "View ["
    call _echo_cstr
    mov rdi, rbx
    mov rsi, r12
    call _echo_e
    LSTR rdi, "] not found."
    call _echo_cstr
    LEAVE

# void _render_file(ptr, len) — one view's contents: render, then the
# @extends layout (in a frame of its own, seeing our variables), then
# ltrim() the whole output as PhpEngine does
FN _render_file
    ENTER 64
    mov rbx, rdi
    mov r12, rsi
    LDG r13, _res_len
    LDG rax, _pending_ext
    mov [rsp], rax
    LDG rax, _pending_ext+8
    mov [rsp + 8], rax
    xor eax, eax
    STG rax, _pending_ext
    STG rax, _pending_ext+8
    LDG rax, _render_count
    cmp rax, 64                         # runaway @extends / @include recursion
    jae 9f
    inc rax
    STG rax, _render_count
    mov rdi, rbx
    mov rsi, r12
    call _render
    LDG r14, _pending_ext
    LDG r15, _pending_ext+8
    mov rax, [rsp]
    STG rax, _pending_ext
    mov rax, [rsp + 8]
    STG rax, _pending_ext+8
    test r14, r14
    jz 5f
    LDG rax, _last_tag_end              # the footer is "\n<?php ... ?>"; the
    lea rcx, [rbx + r12]                # "\n" vanishes when the view ends in "?>"
    cmp rax, rcx
    je 1f
    LSTR rdi, "\n"
    mov esi, 1
    call _echo
1:  mov rdi, r14
    mov rsi, r15
    call _blade_eval
    cmp rax, -1
    je 5f
    TOSTR
    mov [rsp + 32], rax
    mov [rsp + 40], rdx
    mov rdi, rax
    mov rsi, rdx
    call _view_load
    test rax, rax
    jz 4f
    mov r14, rax
    mov r15, rdx
    call _view_frame_push
    mov [rsp + 48], rax
    mov rdi, r14
    mov rsi, r15
    call _render_file
    mov rdi, [rsp + 48]
    call _view_frame_pop
    jmp 5f
4:  mov rdi, [rsp + 32]
    mov rsi, [rsp + 40]
    call _view_not_found
5:  LDG rax, _render_count
    dec rax
    STG rax, _render_count
    mov rdi, r13
    call _response_ltrim_from
    LEAVE
9:  mov rax, [rsp]
    STG rax, _pending_ext
    mov rax, [rsp + 8]
    STG rax, _pending_ext+8
    LEAVE

# ---------------------------------------------------------------------------
#  Expressions — the bridge to Expression.x86_64.s, with error reporting
# ---------------------------------------------------------------------------
# (t, a, b) _blade_eval(ptr, len) — V_UNDEF when the expression failed
FN _blade_eval
    ENTER
    mov rbx, rdi
    mov r12, rsi
    xor eax, eax
    STG rax, _val_error
    call _expr_eval
    LDG r8, _val_error
    test r8, r8
    jz 9f
    mov rdi, rbx
    mov rsi, r12
    call _blade_report
    mov rax, V_UNDEF
    xor edx, edx
    xor ecx, ecx
9:  LEAVE

# void _blade_exec(ptr, len) — @php block statements
FN _blade_exec
    ENTER
    mov rbx, rdi
    mov r12, rsi
    xor eax, eax
    STG rax, _val_error
    call _expr_exec
    LDG rax, _val_error
    test rax, rax
    jz 9f
    mov rdi, rbx
    mov rsi, r12
    call _blade_report
9:  LEAVE

# void _blade_assign(lv_ptr, lv_len, t, a, b) — @foreach targets
FN _blade_assign
    ENTER
    mov rbx, rdi
    mov r12, rsi
    xor eax, eax
    STG rax, _val_error
    call _expr_assign
    LDG rax, _val_error
    test rax, rax
    jz 9f
    mov rdi, rbx
    mov rsi, r12
    call _blade_report
9:  LEAVE

# void _blade_report(expr_ptr, expr_len) — "Blade: <error> in: <expr>" on stderr
FN _blade_report
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov edi, 2
    LSTR rsi, "Blade: "
    mov edx, 7
    call _write_all
    LDG r13, _val_error
    mov rdi, r13
    call _str_len
    mov rdx, rax
    mov rsi, r13
    mov edi, 2
    call _write_all
    mov edi, 2
    LSTR rsi, " in: "
    mov edx, 5
    call _write_all
    mov edi, 2
    mov rsi, rbx
    mov rdx, r12
    call _write_all
    mov edi, 2
    LSTR rsi, "\n"
    mov edx, 1
    call _write_all
    LEAVE

# index _find_top_level(ptr, len, needle_cstr) — first match outside quotes
# and outside (), [], {}; -1 if none
FN _find_top_level
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    xor r14d, r14d                      # offset
    xor r15d, r15d                      # nesting depth
    mov qword ptr [rsp], 0              # open quote char, or 0
1:  cmp r14, r12
    jae 9f
    movzx eax, byte ptr [rbx + r14]
    mov rcx, [rsp]
    test rcx, rcx
    jz 3f
    cmp eax, 92                         # backslash inside a string
    jne 2f
    add r14, 2
    jmp 1b
2:  cmp rax, rcx
    jne 8f
    mov qword ptr [rsp], 0
    jmp 8f
3:  cmp eax, 39
    je 4f
    cmp eax, 34
    jne 5f
4:  mov [rsp], rax
    jmp 8f
5:  cmp eax, 40
    je 6f
    cmp eax, 91
    je 6f
    cmp eax, 123
    je 6f
    cmp eax, 41
    je 7f
    cmp eax, 93
    je 7f
    cmp eax, 125
    je 7f
    test r15, r15
    jnz 8f
    lea rdi, [rbx + r14]
    mov rsi, r12
    sub rsi, r14
    mov rdx, r13
    call _slice_starts_cstr
    test rax, rax
    jz 8f
    mov rax, r14
    LEAVE
6:  inc r15
    jmp 8f
7:  test r15, r15
    jz 8f
    dec r15
8:  inc r14
    jmp 1b
9:  mov rax, -1
    LEAVE

# index _find_close_paren(start, end) — the ')' closing an already-open '(',
# skipping quoted strings (with backslash escapes); -1 if none
FN _find_close_paren
    mov rdx, rdi
    mov ecx, 1                          # depth
    xor r8d, r8d                        # open quote char, or 0
1:  cmp rdx, rsi
    jae 9f
    movzx eax, byte ptr [rdx]
    test r8d, r8d
    jz 2f
    cmp eax, 92
    jne 11f
    add rdx, 2
    jmp 1b
11: cmp eax, r8d
    jne 4f
    xor r8d, r8d
    jmp 4f
2:  cmp eax, 39
    je 12f
    cmp eax, 34
    jne 13f
12: mov r8d, eax
    jmp 4f
13: cmp eax, 40
    jne 3f
    inc rcx
    jmp 4f
3:  cmp eax, 41
    jne 4f
    dec rcx
    jz 8f
4:  inc rdx
    jmp 1b
8:  mov rax, rdx
    sub rax, rdi
    ret
9:  mov rax, -1
    ret

# ---------------------------------------------------------------------------
#  Directive parsing
# ---------------------------------------------------------------------------
# bool _is_word(c) — [A-Za-z0-9_] (PCRE \w); clobbers rcx
FN _is_word
    lea ecx, [rdi - 48]
    cmp ecx, 9
    jbe 1f
    cmp edi, 95
    je 1f
    mov ecx, edi
    or ecx, 0x20
    sub ecx, 97
    cmp ecx, 25
    jbe 1f
    xor eax, eax
    ret
1:  mov eax, 1
    ret

# bool _cstr_eq_ci(cstr, ptr, len) — slice equals the lower-case cstr,
# ignoring the slice's case
FN _cstr_eq_ci
    xor ecx, ecx
1:  movzx eax, byte ptr [rdi + rcx]
    cmp rcx, rdx
    je 3f
    test eax, eax
    jz 8f
    movzx r8d, byte ptr [rsi + rcx]
    lea r9d, [r8 - 65]
    cmp r9d, 25
    ja 2f
    or r8d, 0x20
2:  cmp eax, r8d
    jne 8f
    inc rcx
    jmp 1b
3:  test eax, eax
    jnz 8f
    mov eax, 1
    ret
8:  xor eax, eax
    ret

# entry _dir_parse(at, end) — the directive starting at '@', or 0 if this is
# not one. Blade's rule: '@' not preceded by a word character, then the
# longest \w+ name, then optionally [ \t]* and a balanced (...). Fills _dir_tok.
#   rbx at, r12 end, r13 name start, r14 name len, r15 entry,
#   [rsp] args, [rsp+8] args len, [rsp+16] after, [rsp+24] name end
FN _dir_parse
    ENTER 48
    mov rbx, rdi
    mov r12, rsi
    lea r13, [rdi + 1]                  # name start
    mov r14, r13
1:  cmp r14, r12
    jae 2f
    movzx edi, byte ptr [r14]
    call _is_word
    test eax, eax
    jz 2f
    inc r14
    jmp 1b
2:  sub r14, r13                        # name length
    jz 8f
    movzx edi, byte ptr [rbx - 1]       # \B@ — "a@b" is not a directive
    call _is_word
    test eax, eax
    jz 3f
    mov rdi, rbx                        # ... unless '@' starts the file
    call _view_file_of
    cmp rdx, rbx
    jne 8f
3:  LA r15, _blade_directives
4:  mov rdi, [r15 + DIR_NAME]
    test rdi, rdi
    jz 8f
    mov rsi, r13
    mov rdx, r14
    call _cstr_eq_ci
    test eax, eax
    jnz 5f
    add r15, DIR_SIZE
    jmp 4b
5:  lea rax, [r13 + r14]                # name end
    mov [rsp + 24], rax
6:  cmp rax, r12                        # [ \t]* then '(' => arguments
    jae 7f
    movzx ecx, byte ptr [rax]
    cmp ecx, 32
    je 61f
    cmp ecx, 9
    jne 62f
61: inc rax
    jmp 6b
62: cmp ecx, 40
    jne 7f
    mov [rsp + 16], rax
    lea rdi, [rax + 1]
    mov rsi, r12
    call _find_close_paren
    test rax, rax
    js 7f
    mov rcx, [rsp + 16]
    inc rcx                             # args
    mov [rsp], rcx
    mov [rsp + 8], rax                  # args length
    lea rax, [rcx + rax + 1]            # after ')'
    mov [rsp + 16], rax
    jmp 70f
7:  mov qword ptr [rsp], 0              # no (...): the whitespace stays text
    mov qword ptr [rsp + 8], 0
    mov rax, [rsp + 24]
    mov [rsp + 16], rax
70: mov rax, [r15 + DIR_FLAGS]
    mov rcx, rax
    and rcx, 7
    mov rdx, rax
    shr rdx, DF_ALT_SHIFT
    and rdx, 7
    test rax, DF_IF_ARGS
    jz 71f
    cmp qword ptr [rsp], 0
    jne 71f
    mov rcx, rdx
71: test rax, DF_IF_NOARGS
    jz 72f
    cmp qword ptr [rsp], 0
    je 72f
    mov rcx, rdx
72: test rax, DF_IF_COMMA               # a top-level ',' in the args
    jz 73f
    cmp qword ptr [rsp], 0
    je 73f
    mov [rsp + 32], rcx
    mov [rsp + 40], rdx
    mov rdi, [rsp]
    mov rsi, [rsp + 8]
    LSTR rdx, ","
    call _find_top_level
    mov rcx, [rsp + 32]
    test rax, rax
    js 73f
    mov rcx, [rsp + 40]
73: LA rax, _dir_tok
    mov [rax + DT_ENTRY], r15
    mov [rax + DT_NAME], r13
    mov [rax + DT_NLEN], r14
    mov rdx, [rsp]
    mov [rax + DT_ARGS], rdx
    mov rdx, [rsp + 8]
    mov [rax + DT_ALEN], rdx
    mov rdx, [rsp + 16]
    mov [rax + DT_AFTER], rdx
    mov [rax + DT_KIND], rcx
    mov rax, r15
    LEAVE
8:  xor eax, eax
    LEAVE

# at _dir_find_end(ptr, end) — the next MID or CLOSE directive at nesting
# depth 0 (nested blocks, comments and raw blocks are stepped over), or 0.
# _dir_tok describes it.
FN _dir_find_end
    ENTER
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d                      # depth
1:  cmp rbx, r12
    jae 9f
    movzx eax, byte ptr [rbx]
    cmp eax, 123
    je 20f
    cmp eax, 64
    je 30f
21: inc rbx
    jmp 1b
20: mov rdi, rbx                        # {{-- comment --}}
    mov rsi, r12
    sub rsi, rbx
    LSTR rdx, "{{--"
    call _slice_starts_cstr
    test rax, rax
    jz 21b
    lea rdi, [rbx + 4]
    mov rsi, r12
    sub rsi, rdi
    LSTR rdx, "--}}"
    call _mem_find_cstr
    test rax, rax
    js 9f
    lea rbx, [rbx + rax + 8]
    jmp 1b
30: lea rax, [rbx + 1]
    cmp rax, r12
    jae 9f
    cmp byte ptr [rbx + 1], 64          # "@@name" is text
    jne 31f
    add rbx, 2
    jmp 1b
31: mov rdi, rbx
    mov rsi, r12
    call _dir_parse
    test rax, rax
    jz 21b
    LA rax, _dir_tok
    mov rcx, [rax + DT_KIND]
    mov r14, [rax + DT_AFTER]
    cmp rcx, DK_OPEN
    jne 32f
    inc r13
    jmp 39f
32: cmp rcx, DK_CLOSE
    jne 33f
    test r13, r13
    jz 8f
    dec r13
    jmp 39f
33: cmp rcx, DK_MID
    jne 34f
    test r13, r13
    jz 8f
    jmp 39f
34: cmp rcx, DK_RAW
    jne 39f
    mov rcx, [rax + DT_ENTRY]
    mov r15, [rcx + DIR_RAWEND]
    mov rdi, r14
    mov rsi, r12
    sub rsi, r14
    mov rdx, r15
    call _mem_find_cstr
    test rax, rax
    js 9f
    add r14, rax
    mov rdi, r15
    call _str_len
    add r14, rax
39: mov rbx, r14
    jmp 1b
8:  mov rax, rbx
    LEAVE
9:  xor eax, eax
    LEAVE

# at _dir_skip_block(ptr, end) — the CLOSE directive ending the block whose
# body starts at ptr (depth-0 MIDs are passed over), or 0. _dir_tok describes it.
FN _dir_skip_block
    ENTER
    mov rbx, rdi
    mov r12, rsi
1:  mov rdi, rbx
    mov rsi, r12
    call _dir_find_end
    test rax, rax
    jz 9f
    LA rcx, _dir_tok
    cmp qword ptr [rcx + DT_KIND], DK_CLOSE
    je 9f
    mov rbx, [rcx + DT_AFTER]
    jmp 1b
9:  LEAVE

# cursor _tok_next(end) — after the parsed directive, and the one newline
# PHP's "?>" swallows
FN _tok_next
    mov rsi, rdi
    LA rax, _dir_tok
    mov rdi, [rax + DT_AFTER]
    jmp _skip_nl

# ---------------------------------------------------------------------------
#  The control stack — running loops and @switch blocks. Each _render owns
#  the entries from _ctl_base up, so @break can't escape an @include.
# ---------------------------------------------------------------------------
# entry _ctl_push() — a zeroed entry, or 0 when full
FN _ctl_push
    LDG rcx, _ctl_top
    cmp rcx, MAX_CTL
    jae 8f
    LA rax, _ctl_stack
    imul rdx, rcx, CT_SIZE
    add rax, rdx
    inc rcx
    STG rcx, _ctl_top
    xor ecx, ecx
1:  mov qword ptr [rax + rcx], 0
    add rcx, 8
    cmp rcx, CT_SIZE
    jb 1b
    ret
8:  xor eax, eax
    ret

# entry _ctl_peek() — the innermost entry of this render, or 0
FN _ctl_peek
    LDG rcx, _ctl_top
    LDG rdx, _ctl_base
    cmp rcx, rdx
    jbe 8f
    dec rcx
    LA rax, _ctl_stack
    imul rcx, rcx, CT_SIZE
    add rax, rcx
    ret
8:  xor eax, eax
    ret

# cursor _ctl_pop_exit() — leave the innermost construct: pop it (a foreach
# also pops its $loop) and return its CT_AFTER
FN _ctl_pop_exit
    ENTER
    call _ctl_peek
    test rax, rax
    jz 8f
    mov rbx, rax
    LDG rcx, _ctl_top
    dec rcx
    STG rcx, _ctl_top
    cmp qword ptr [rbx + CT_KIND], CT_FOREACH
    jne 5f
    mov r12, [rbx + CT_LOOP]            # popLoop(); $loop = parent or null
    test r12, r12
    jz 5f
    mov rcx, [r12 + LOOP_PARENT]
    STG rcx, _current_loop
    LSTR rdi, "loop"
    mov esi, 4
    call _var_slot
    mov rcx, [r12 + LOOP_PARENT]
    test rcx, rcx
    jz 4f
    mov qword ptr [rax], V_OBJECT
    mov qword ptr [rax + 8], OBJ_LOOP
    mov [rax + 16], rcx
    jmp 5f
4:  xor ecx, ecx
    mov [rax], rcx
    mov [rax + 8], rcx
    mov [rax + 16], rcx
5:  mov rax, [rbx + CT_AFTER]
    LEAVE
8:  xor eax, eax
    LEAVE

# cursor _ctl_advance(entry) — end of one pass through a loop body (the
# closing directive, or @continue): start the next pass, or leave the loop.
# The entry must be the innermost one.
FN _ctl_advance
    ENTER
    mov rbx, rdi
    mov rax, [rbx + CT_INDEX]
    inc rax
    mov [rbx + CT_INDEX], rax
    cmp rax, MAX_ITER
    jae 8f
    mov rax, [rbx + CT_KIND]
    cmp rax, CT_FOREACH
    jne 2f
    mov rdi, rbx
    call _foreach_step
    jmp 7f
2:  cmp rax, CT_FOR
    jne 3f
    mov rdi, [rbx + CT_P2]              # for: the step expressions
    mov rsi, [rbx + CT_L2]
    call _eval_list
3:  mov rdi, [rbx + CT_P1]              # for/while: the condition
    mov rsi, [rbx + CT_L1]
    call _eval_list
    TRUTHY
7:  test rax, rax
    jz 8f
    mov rax, [rbx + CT_BODY]
    LEAVE
8:  call _ctl_pop_exit
    LEAVE

# bool _foreach_step(entry) — bind the targets and $loop for iteration
# CT_INDEX; false when the collection is exhausted
FN _foreach_step
    ENTER
    mov rbx, rdi
    mov r12, [rbx + CT_INDEX]
    mov rax, [rbx + CT_COLL]
    cmp rax, V_ARRAY
    je 1f
    cmp rax, V_TABLE
    je 3f
    jmp 8f
1:  mov rax, [rbx + CT_COLL + 8]        # array entry
    cmp r12, [rax + ARR_COUNT]
    jae 8f
    imul r13, r12, ENT_SIZE
    add r13, [rax + ARR_ENTRIES]
    mov rdi, [rbx + CT_P1]
    mov rsi, [rbx + CT_L1]
    test rdi, rdi
    jz 2f
    mov rdx, [r13 + ENT_KEY + SLOT_T]
    mov rcx, [r13 + ENT_KEY + SLOT_A]
    mov r8, [r13 + ENT_KEY + SLOT_B]
    call _blade_assign
2:  mov rdi, [rbx + CT_P2]
    mov rsi, [rbx + CT_L2]
    mov rdx, [r13 + ENT_VAL + SLOT_T]
    mov rcx, [r13 + ENT_VAL + SLOT_A]
    mov r8, [r13 + ENT_VAL + SLOT_B]
    call _blade_assign
    jmp 5f
3:  mov rax, [rbx + CT_COLL + 8]        # table row
    cmp r12, [rax + COLL_COUNT]
    jae 8f
    mov rdi, [rbx + CT_P1]
    mov rsi, [rbx + CT_L1]
    test rdi, rdi
    jz 4f
    mov edx, V_INT
    mov rcx, r12
    xor r8d, r8d
    call _blade_assign
4:  mov rax, [rbx + CT_COLL + 8]
    mov r8, [rax + COLL_NFIELDS]
    imul r8, r12
    shl r8, 3
    add r8, [rax + COLL_ROWS]
    mov rcx, rax
    mov edx, V_ROW
    mov rdi, [rbx + CT_P2]
    mov rsi, [rbx + CT_L2]
    call _blade_assign
5:  mov r14, [rbx + CT_LOOP]            # $loop = $__env->getLastLoop()
    mov [r14 + LOOP_INDEX], r12
    LSTR rdi, "loop"
    mov esi, 4
    call _var_slot
    mov qword ptr [rax], V_OBJECT
    mov qword ptr [rax + 8], OBJ_LOOP
    mov [rax + 16], r14
    mov eax, 1
    LEAVE
8:  xor eax, eax
    LEAVE

# (t, a, b) _eval_list(ptr, len) — PHP's comma list in a for(;;) clause:
# evaluate each expression, return the last value; true when empty
FN _eval_list
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13d, V_BOOL
    mov r14d, 1
    xor r15d, r15d
1:  mov rdi, rbx
    mov rsi, r12
    call _trim
    test rdx, rdx
    jz 9f
    mov rdi, rbx
    mov rsi, r12
    LSTR rdx, ","
    call _find_top_level
    test rax, rax
    jns 2f
    mov rax, r12
2:  mov [rsp], rax
    mov rdi, rbx
    mov rsi, rax
    call _blade_eval
    mov r13, rax
    mov r14, rdx
    mov r15, rcx
    mov rax, [rsp]
    cmp rax, r12
    jae 9f
    inc rax
    add rbx, rax
    sub r12, rax
    jmp 1b
9:  mov rax, r13
    mov rdx, r14
    mov rcx, r15
    LEAVE

# ---------------------------------------------------------------------------
#  The renderer
# ---------------------------------------------------------------------------
# void _render(ptr, len)   rbx cursor, r12 end, r15 the caller's _ctl_base
FN _render
    ENTER
    LDG r15, _ctl_base                  # this render's control-stack frame
    LDG rax, _ctl_top
    STG rax, _ctl_base
    LA rax, _view_depth
    mov rcx, [rax]
    inc rcx
    mov [rax], rcx
    cmp rcx, 64
    ja Lr_done
    mov rbx, rdi
    lea r12, [rdi + rsi]
Lr_loop:
    cmp rbx, r12
    jae Lr_done
    mov r13, rbx
1:  cmp r13, r12
    jae 2f
    movzx eax, byte ptr [r13]
    cmp eax, 123
    je 2f
    cmp eax, 64
    je 2f
    cmp eax, 60
    je 2f
    inc r13
    jmp 1b
2:  cmp r13, rbx
    je 3f
    mov rdi, rbx
    mov rsi, r13
    sub rsi, rbx
    call _echo
    mov rbx, r13
    jmp Lr_loop
3:  cmp byte ptr [rbx], 64
    je Lr_at
    cmp byte ptr [rbx], 60
    je Lr_tag
    AT "{{--", Lr_comment
    AT "{{", Lr_echo
    AT "{!!", Lr_raw
    jmp Lr_literal1

Lr_comment:
    lea rdi, [rbx + 4]
    mov rsi, r12
    sub rsi, rdi
    LSTR rdx, "--}}"
    call _mem_find_cstr
    test rax, rax
    js Lr_done
    lea rbx, [rbx + rax + 8]
    jmp Lr_loop

Lr_echo:
    lea r13, [rbx + 2]
    mov rdi, r13
    mov rsi, r12
    sub rsi, r13
    LSTR rdx, "}}"
    call _mem_find_cstr
    test rax, rax
    js Lr_literal1
    mov r14, rax
    mov rdi, r13
    mov rsi, r14
    call _blade_eval
    cmp rax, -1                         # failed: output nothing
    je 4f
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _echo_value_e                  # e(): Htmlable values are not escaped
4:  lea rbx, [r13 + r14 + 2]
    STG rbx, _last_tag_end
    jmp Lr_loop

Lr_raw:
    lea r13, [rbx + 3]
    mov rdi, r13
    mov rsi, r12
    sub rsi, r13
    LSTR rdx, "!!}"
    call _mem_find_cstr
    test rax, rax
    js Lr_literal1
    mov r14, rax
    mov rdi, r13
    mov rsi, r14
    call _blade_eval
    cmp rax, -1
    je 4f
    TOSTR
    mov rdi, rax
    mov rsi, rdx
    call _echo
4:  lea rbx, [r13 + r14 + 3]
    STG rbx, _last_tag_end
    jmp Lr_loop

Lr_tag:                                 # <x-component> / <x-slot> (Components.x86_64.s)
    mov rdi, rbx
    mov rsi, r12
    call _comp_tag
    test rax, rax
    jz Lr_literal1
    mov rbx, rax
    jmp Lr_loop

Lr_literal1:
    mov rdi, rbx
    mov esi, 1
    call _echo
    inc rbx
    jmp Lr_loop

Lr_at:
    AT "@@", Lr_atat
    AT "@{{", Lr_atbrace
    mov rdi, rbx
    mov rsi, r12
    call _dir_parse
    test rax, rax
    jz Lr_literal1
    mov r13, [rax + DIR_HANDLER]        # cursor handler(at, end)
    LA rax, _dir_tok
    mov r14, [rax + DT_AFTER]
    mov rdi, rbx
    mov rsi, r12
    call r13
    mov rbx, rax
    LA rax, _dir_tok                    # the last tag handled: a closing
    mov rcx, [rax + DT_AFTER]           # directive the handler jumped to, or ours
    cmp rcx, r14
    jbe 1f
    cmp rcx, rbx
    ja 1f
    mov r14, rcx
1:  LA rax, _bd_extends                 # (@extends compiles to nothing)
    cmp r13, rax
    je Lr_loop
    STG r14, _last_tag_end
    jmp Lr_loop

Lr_atat:
    lea rdi, [rbx + 1]
    mov esi, 1
    call _echo
    add rbx, 2
    jmp Lr_loop

Lr_atbrace:                             # @{{ => literal "{{"
    lea rdi, [rbx + 1]
    mov esi, 2
    call _echo
    add rbx, 3
    jmp Lr_loop

Lr_done:
1:  call _ctl_peek                      # unwind constructs left open
    test rax, rax
    jz 2f
    call _ctl_pop_exit
    jmp 1b
2:  STG r15, _ctl_base
    LA rax, _view_depth
    dec qword ptr [rax]
    LEAVE

# ---------------------------------------------------------------------------
#  Directive handlers: cursor handler(at, end), the directive in _dir_tok.
#  Statement directives compile to <?php ... ?>, so most end in _tok_next.
# ---------------------------------------------------------------------------
# @endif @endunless @endisset @endempty @endenv @endproduction @endforelse
# @endonce — nothing left to do
FN _bd_end
    mov rdi, rsi
    jmp _tok_next

# cursor _if_tail(cond, end) — the rest of an @if-like directive: run the
# body, or jump to the first @elseif that holds, the @else, or past the end
FN _if_tail
    ENTER
    mov r12, rsi
    LA rax, _dir_tok
    mov rbx, [rax + DT_AFTER]
    test rdi, rdi
    jz 1f
    mov rdi, rbx
    mov rsi, r12
    call _skip_nl
    LEAVE
1:  mov rdi, rbx
    mov rsi, r12
    call _dir_find_end
    test rax, rax
    jz 8f
    LA rax, _dir_tok
    mov rbx, [rax + DT_AFTER]
    cmp qword ptr [rax + DT_KIND], DK_CLOSE
    je 7f
    mov rcx, [rax + DT_ENTRY]
    mov rcx, [rcx + DIR_HANDLER]
    LA rdx, _bd_else_auth               # @elseauth / @elseguest (Auth/Guard)
    cmp rcx, rdx
    jne 2f
    call _else_auth_cond
    test rax, rax
    jz 1b
    jmp 7f
2:  LA rdx, _bd_else
    cmp rcx, rdx
    jne 1b
    cmp qword ptr [rax + DT_NLEN], 4    # "else"
    je 7f
    mov rdi, [rax + DT_ARGS]            # "elseif"
    mov rsi, [rax + DT_ALEN]
    test rdi, rdi
    jz 1b
    call _blade_eval
    TRUTHY
    test rax, rax
    jz 1b
7:  mov rdi, rbx
    mov rsi, r12
    call _skip_nl
    LEAVE
8:  mov rax, r12
    LEAVE

# @if(cond)
FN _bd_if
    ENTER
    mov r12, rsi
    LA rax, _dir_tok
    mov rdi, [rax + DT_ARGS]
    mov rsi, [rax + DT_ALEN]
    call _blade_eval
    TRUTHY
    mov rdi, rax
    mov rsi, r12
    call _if_tail
    LEAVE

# @unless(cond)
FN _bd_unless
    ENTER
    mov r12, rsi
    LA rax, _dir_tok
    mov rdi, [rax + DT_ARGS]
    mov rsi, [rax + DT_ALEN]
    call _blade_eval
    TRUTHY
    xor rax, 1
    mov rdi, rax
    mov rsi, r12
    call _if_tail
    LEAVE

# @isset(...) / @empty(...) — the name and its (...) are already the PHP
# expression isset(...) / empty(...)
FN _bd_isset
    ENTER
    mov r12, rsi
    LA rax, _dir_tok
    mov rdi, [rax + DT_NAME]
    mov rcx, [rax + DT_ARGS]
    mov rdx, [rax + DT_ALEN]
    xor r8d, r8d
    test rcx, rcx
    jz 1f
    lea rsi, [rcx + rdx + 1]
    sub rsi, rdi
    call _blade_eval
    TRUTHY
    mov r8, rax
1:  mov rdi, r8
    mov rsi, r12
    call _if_tail
    LEAVE

# @empty(x) is a conditional; a bare @empty ends a @forelse body
FN _bd_empty
    LA rax, _dir_tok
    cmp qword ptr [rax + DT_ARGS], 0
    jne _bd_isset
    jmp _bd_loop_end

# @env('local') / @env(['local', 'staging']) / @env('a', 'b') —
# app()->environment(...): does APP_ENV equal any of them
#   rbx env ptr, [rsp] env len, r12 end, r13/r14 remaining args, r15 result,
#   [rsp+8] comma, [rsp+16] array cursor, [rsp+24] entries left
FN _bd_env
    ENTER 32
    mov r12, rsi
    call _app_env
    mov rbx, rax
    mov [rsp], rdx
    LA rax, _dir_tok
    mov r13, [rax + DT_ARGS]
    mov r14, [rax + DT_ALEN]
    xor r15d, r15d                      # result
    test r13, r13
    jz 9f
1:  mov rdi, r13
    mov rsi, r14
    LSTR rdx, ","
    call _find_top_level
    test rax, rax
    jns 2f
    mov rax, r14
2:  mov [rsp + 8], rax
    mov rdi, r13
    mov rsi, rax
    call _blade_eval
    cmp rax, V_STR
    jne 4f
    mov rsi, rdx
    mov rdx, rcx
    mov rcx, rbx
    mov r8, [rsp]
    call _slice_eq
    or r15, rax
    jmp 6f
4:  cmp rax, V_ARRAY
    jne 6f
    mov rax, [rdx + ARR_ENTRIES]
    mov [rsp + 16], rax
    mov rax, [rdx + ARR_COUNT]
    mov [rsp + 24], rax
5:  cmp qword ptr [rsp + 24], 0
    je 6f
    mov rax, [rsp + 16]
    cmp qword ptr [rax + ENT_VAL + SLOT_T], V_STR
    jne 51f
    mov rsi, [rax + ENT_VAL + SLOT_A]
    mov rdx, [rax + ENT_VAL + SLOT_B]
    mov rcx, rbx
    mov r8, [rsp]
    call _slice_eq
    or r15, rax
51: add qword ptr [rsp + 16], ENT_SIZE
    dec qword ptr [rsp + 24]
    jmp 5b
6:  mov rax, [rsp + 8]
    cmp rax, r14
    jae 9f
    inc rax
    add r13, rax
    sub r14, rax
    jmp 1b
9:  mov rdi, r15
    mov rsi, r12
    call _if_tail
    LEAVE

# @production — app()->environment('production')
FN _bd_production
    ENTER
    mov r12, rsi
    call _app_env
    mov rcx, rax
    mov r8, rdx
    LSTR rsi, "production"
    mov edx, 10
    call _slice_eq
    mov rdi, rax
    mov rsi, r12
    call _if_tail
    LEAVE

# (ptr, len) _app_env() — APP_ENV, "production" when unset
FN _app_env
    sub rsp, 8
    LSTR rdi, "APP_ENV"
    call _env
    test rax, rax
    jnz 1f
    LSTR rax, "production"
    mov edx, 10
1:  add rsp, 8
    ret

# bool _slice_eq(_, p1, l1, p2, l2) — rdi ignored (so a V_STR value's
# (t, a, b) can be passed straight through)
FN _slice_eq
    cmp rdx, r8
    jne 8f
    mov rdi, rsi
    mov rsi, rcx
    jmp _mem_eq
8:  xor eax, eax
    ret

# @elseif / @else reached from a branch that ran: skip to the block's end
FN _bd_else
    ENTER
    mov r12, rsi
    LA rax, _dir_tok
    mov rdi, [rax + DT_AFTER]
    mov rsi, r12
    call _dir_skip_block
    test rax, rax
    jz 8f
    mov rdi, r12
    call _tok_next
    LEAVE
8:  mov rax, r12
    LEAVE

# @switch(x) — compiled as "switch(x):" with the text up to the first @case
# inside the PHP tag, so that text never prints. Jumps to the matching @case
# (loose ==, in order), else @default, else past @endswitch.
#   rbx cursor, r12 end, r13 matching case body, r14 @default body,
#   r15 @endswitch, [rsp] subject, [rsp+24] after
FN _bd_switch
    ENTER 32
    mov r12, rsi
    LA rax, _dir_tok
    mov rdi, [rax + DT_ARGS]
    mov rsi, [rax + DT_ALEN]
    mov rbx, [rax + DT_AFTER]
    call _blade_eval
    mov [rsp], rax                      # the subject
    mov [rsp + 8], rdx
    mov [rsp + 16], rcx
    xor r13d, r13d
    xor r14d, r14d
1:  mov rdi, rbx
    mov rsi, r12
    call _dir_find_end
    test rax, rax
    jz 8f
    mov r15, rax
    LA rax, _dir_tok
    mov rbx, [rax + DT_AFTER]
    cmp qword ptr [rax + DT_KIND], DK_CLOSE
    je 5f
    mov rcx, [rax + DT_ENTRY]
    mov rcx, [rcx + DIR_HANDLER]
    LA rdx, _bd_case
    cmp rcx, rdx
    jne 1b
    test r13, r13                       # matched already: just find the end
    jnz 1b
    cmp qword ptr [rax + DT_NLEN], 7    # "default"
    je 3f
    mov rdi, [rax + DT_ARGS]
    mov rsi, [rax + DT_ALEN]
    test rdi, rdi
    jz 1b
    call _blade_eval
    mov r9, rcx
    mov r8, rdx
    mov rcx, rax
    mov rdi, [rsp]
    mov rsi, [rsp + 8]
    mov rdx, [rsp + 16]
    call _val_loose_eq
    test rax, rax
    jz 1b
    mov rdi, rbx
    mov rsi, r12
    call _skip_nl
    mov r13, rax
    jmp 1b
3:  test r14, r14
    jnz 1b
    mov rdi, rbx
    mov rsi, r12
    call _skip_nl
    mov r14, rax
    jmp 1b
5:  mov rdi, rbx                        # r15 = @endswitch
    mov rsi, r12
    call _skip_nl
    mov [rsp + 24], rax
    test r13, r13
    jnz 6f
    mov r13, r14
    test r13, r13
    jnz 6f
    jmp 9f                              # rax = after
6:  call _ctl_push
    test rax, rax
    jz 7f
    mov qword ptr [rax + CT_KIND], CT_SWITCH
    mov [rax + CT_CLOSE], r15
    mov rcx, [rsp + 24]
    mov [rax + CT_AFTER], rcx
7:  mov rax, r13
9:  LEAVE
8:  mov rax, r12
    LEAVE

# @case / @default reached by falling through
FN _bd_case
    mov rdi, rsi
    jmp _tok_next

# @endswitch
FN _bd_endswitch
    ENTER
    mov rbx, rdi
    mov r12, rsi
    call _ctl_peek
    test rax, rax
    jz 1f
    cmp qword ptr [rax + CT_KIND], CT_SWITCH
    jne 1f
    cmp [rax + CT_CLOSE], rbx
    jne 1f
    call _ctl_pop_exit
1:  mov rdi, r12
    call _tok_next
    LEAVE

# @break / @break(cond) — leave the innermost loop or @switch
FN _bd_break
    ENTER
    mov r12, rsi
    LA rax, _dir_tok
    mov rdi, [rax + DT_ARGS]
    mov rsi, [rax + DT_ALEN]
    test rdi, rdi
    jz 1f
    call _blade_eval
    TRUTHY
    test rax, rax
    jz 7f
1:  call _ctl_peek
    test rax, rax
    jz 7f
    call _ctl_pop_exit
    LEAVE
7:  mov rdi, r12
    call _tok_next
    LEAVE

# @continue / @continue(cond) — next pass of the innermost loop (PHP treats
# a @switch as a loop here, so inside one it acts like @break)
FN _bd_continue
    ENTER
    mov r12, rsi
    LA rax, _dir_tok
    mov rdi, [rax + DT_ARGS]
    mov rsi, [rax + DT_ALEN]
    test rdi, rdi
    jz 1f
    call _blade_eval
    TRUTHY
    test rax, rax
    jz 7f
1:  call _ctl_peek
    test rax, rax
    jz 7f
    cmp qword ptr [rax + CT_KIND], CT_SWITCH
    jne 2f
    call _ctl_pop_exit
    LEAVE
2:  mov rdi, rax
    call _ctl_advance
    LEAVE
7:  mov rdi, r12
    call _tok_next
    LEAVE

# @endforeach @endfor @endwhile, and a bare @empty in @forelse: if this is
# the innermost loop's closing directive, take the next pass
FN _bd_loop_end
    ENTER
    mov rbx, rdi
    mov r12, rsi
    call _ctl_peek
    test rax, rax
    jz 1f
    cmp [rax + CT_CLOSE], rbx
    jne 1f
    mov rdi, rax
    call _ctl_advance
    LEAVE
1:  mov rdi, r12
    call _tok_next
    LEAVE

# @foreach(EXPR as $v) / (EXPR as $k => $v)
FN _bd_foreach
    xor edx, edx
    jmp _foreach_begin

# @forelse(EXPR as ...) ... @empty ... @endforelse
FN _bd_forelse
    mov edx, 1
    jmp _foreach_begin

# cursor _foreach_begin(at, end, is_forelse)
#   rbx entry, r12 end, r13/r14 args, r15 body,
#   [rsp] scratch (found directive, then " as " offset),
#   [rsp+8] after the bare @empty, [rsp+16] is_forelse / scratch,
#   [rsp+24] the bare @empty / scratch, [rsp+32] after / scratch
FN _foreach_begin
    ENTER 48
    mov r12, rsi
    mov [rsp + 16], rdx
    LA rax, _dir_tok
    mov r13, [rax + DT_ARGS]
    mov r14, [rax + DT_ALEN]
    mov rdi, [rax + DT_AFTER]
    mov rsi, r12
    call _skip_nl
    mov r15, rax                        # body
    mov qword ptr [rsp + 8], 0          # forelse: after the bare @empty
    mov qword ptr [rsp + 24], 0         # the bare @empty
    mov rdi, rax
1:  mov rsi, r12                        # find the end of the body
    call _dir_find_end
    test rax, rax
    jz 8f
    mov [rsp], rax
    LA rcx, _dir_tok
    cmp qword ptr [rcx + DT_KIND], DK_CLOSE
    je 3f
    cmp qword ptr [rsp + 16], 0         # a depth-0 MID: @forelse's @empty?
    je 2f
    cmp qword ptr [rsp + 24], 0
    jne 2f
    mov rdx, [rcx + DT_ENTRY]
    mov rdx, [rdx + DIR_HANDLER]
    LA r8, _bd_empty
    cmp rdx, r8
    jne 2f
    mov [rsp + 24], rax
    mov rdi, r12
    call _tok_next
    mov [rsp + 8], rax
    mov rdi, rax
    jmp 1b
2:  LA rcx, _dir_tok
    mov rdi, [rcx + DT_AFTER]
    jmp 1b
3:  cmp qword ptr [rsp + 24], 0         # CT_CLOSE: @empty if present, else the end
    jne 4f
    mov rax, [rsp]
    mov [rsp + 24], rax
4:  mov rdi, r12
    call _tok_next
    mov [rsp + 32], rax                 # after the whole construct
    call _ctl_push
    test rax, rax
    jz 8f
    mov rbx, rax
    mov qword ptr [rbx + CT_KIND], CT_FOREACH
    mov [rbx + CT_BODY], r15
    mov rax, [rsp + 24]
    mov [rbx + CT_CLOSE], rax
    mov rax, [rsp + 32]
    mov [rbx + CT_AFTER], rax
    mov rax, [rsp + 8]
    mov [rbx + CT_EMPTY], rax
    mov rdi, r13                        # "EXPR as TARGETS"
    mov rsi, r14
    LSTR rdx, " as "
    call _find_top_level
    test rax, rax
    js 6f
    mov [rsp], rax
    lea rdi, [r13 + rax + 4]
    mov rsi, r14
    sub rsi, rax
    sub rsi, 4
    call _trim
    mov [rsp + 16], rax
    mov [rsp + 24], rdx
    mov rdi, rax
    mov rsi, rdx
    LSTR rdx, "=>"
    call _find_top_level
    test rax, rax
    js 41f
    mov [rsp + 32], rax
    mov rdi, [rsp + 16]
    mov rsi, rax
    call _trim
    mov [rbx + CT_P1], rax              # $key
    mov [rbx + CT_L1], rdx
    mov rax, [rsp + 32]
    mov rdi, [rsp + 16]
    lea rdi, [rdi + rax + 2]
    mov rsi, [rsp + 24]
    sub rsi, rax
    sub rsi, 2
    call _trim
    mov [rbx + CT_P2], rax              # $value
    mov [rbx + CT_L2], rdx
    jmp 5f
41: mov rax, [rsp + 16]
    mov [rbx + CT_P2], rax
    mov rax, [rsp + 24]
    mov [rbx + CT_L2], rax
5:  mov rdi, r13                        # the collection
    mov rsi, [rsp]
    call _blade_eval
    mov [rbx + CT_COLL], rax
    mov [rbx + CT_COLL + 8], rdx
    mov [rbx + CT_COLL + 16], rcx
    mov qword ptr [rsp + 16], -1        # count, if countable
    cmp rax, V_ARRAY
    je 51f
    cmp rax, V_TABLE
    jne 52f
51: mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _val_count
    mov [rsp + 16], rax
52: mov edi, LOOP_SIZE                  # $__env->addLoop()
    call _arena_alloc
    test rax, rax
    jz 6f
    LDG rcx, _current_loop
    mov qword ptr [rax + LOOP_INDEX], 0
    mov rdx, [rsp + 16]
    mov [rax + LOOP_COUNT], rdx
    xor edx, edx
    test rcx, rcx
    jz 53f
    mov rdx, [rcx + LOOP_DEPTH]
53: inc rdx
    mov [rax + LOOP_DEPTH], rdx
    mov [rax + LOOP_PARENT], rcx
    STG rax, _current_loop
    mov [rbx + CT_LOOP], rax
    cmp qword ptr [rbx + CT_COLL], V_ARRAY  # iterate a snapshot: writes to the
    jne 54f                                 # variable must copy, not mutate it
    mov rcx, [rbx + CT_COLL + 8]
    mov qword ptr [rcx + ARR_OWNER], 0
54: mov rdi, rbx
    call _foreach_step
    test rax, rax
    jz 6f
    mov rax, [rbx + CT_BODY]
    LEAVE
6:  mov r13, [rbx + CT_EMPTY]           # nothing to iterate
    call _ctl_pop_exit
    test r13, r13
    jz 7f
    mov rax, r13                        # @forelse: run the @empty branch
7:  LEAVE
8:  mov rax, r12
    LEAVE

# @for(init; cond; step)
#   rbx entry, r12 end, r13/r14 args (r14 later the cond length), r15 body,
#   [rsp] @endfor, [rsp+8] after, [rsp+16] init length, [rsp+24] cond start,
#   [rsp+32] length from cond start
FN _bd_for
    ENTER 48
    mov r12, rsi
    LA rax, _dir_tok
    mov r13, [rax + DT_ARGS]
    mov r14, [rax + DT_ALEN]
    mov rdi, [rax + DT_AFTER]
    mov rsi, r12
    call _skip_nl
    mov r15, rax                        # body
    mov rdi, rax
    mov rsi, r12
    call _dir_skip_block
    test rax, rax
    jz 8f
    mov [rsp], rax                      # @endfor
    mov rdi, r12
    call _tok_next
    mov [rsp + 8], rax                  # after
    mov rdi, r13
    mov rsi, r14
    LSTR rdx, ";"
    call _find_top_level
    test rax, rax
    js 7f
    mov [rsp + 16], rax                 # init length
    lea rcx, [r13 + rax + 1]            # cond start
    mov [rsp + 24], rcx
    mov rdx, r14
    sub rdx, rax
    dec rdx
    mov [rsp + 32], rdx
    mov rdi, rcx
    mov rsi, rdx
    LSTR rdx, ";"
    call _find_top_level
    test rax, rax
    js 7f
    mov r14, rax                        # cond length
    call _ctl_push
    test rax, rax
    jz 7f
    mov rbx, rax
    mov qword ptr [rbx + CT_KIND], CT_FOR
    mov [rbx + CT_BODY], r15
    mov rax, [rsp]
    mov [rbx + CT_CLOSE], rax
    mov rax, [rsp + 8]
    mov [rbx + CT_AFTER], rax
    mov rax, [rsp + 24]
    mov [rbx + CT_P1], rax
    mov [rbx + CT_L1], r14
    lea rax, [rax + r14 + 1]
    mov [rbx + CT_P2], rax
    mov rax, [rsp + 32]
    sub rax, r14
    dec rax
    mov [rbx + CT_L2], rax
    mov rdi, r13
    mov rsi, [rsp + 16]
    call _eval_list                     # init
    mov rdi, [rbx + CT_P1]
    mov rsi, [rbx + CT_L1]
    call _eval_list
    TRUTHY
    test rax, rax
    jz 6f
    mov rax, r15
    LEAVE
6:  call _ctl_pop_exit
    LEAVE
7:  mov rax, [rsp + 8]                  # malformed: skip the loop
    LEAVE
8:  mov rax, r12
    LEAVE

# @while(cond)
FN _bd_while
    ENTER 16
    mov r12, rsi
    LA rax, _dir_tok
    mov r13, [rax + DT_ARGS]
    mov r14, [rax + DT_ALEN]
    mov rdi, [rax + DT_AFTER]
    mov rsi, r12
    call _skip_nl
    mov r15, rax                        # body
    mov rdi, rax
    mov rsi, r12
    call _dir_skip_block
    test rax, rax
    jz 8f
    mov [rsp], rax                      # @endwhile
    mov rdi, r12
    call _tok_next
    mov [rsp + 8], rax                  # after
    call _ctl_push
    test rax, rax
    jz 7f
    mov rbx, rax
    mov qword ptr [rbx + CT_KIND], CT_WHILE
    mov [rbx + CT_BODY], r15
    mov rax, [rsp]
    mov [rbx + CT_CLOSE], rax
    mov rax, [rsp + 8]
    mov [rbx + CT_AFTER], rax
    mov [rbx + CT_P1], r13
    mov [rbx + CT_L1], r14
    mov rdi, r13
    mov rsi, r14
    call _eval_list
    TRUTHY
    test rax, rax
    jz 6f
    mov rax, r15
    LEAVE
6:  call _ctl_pop_exit
    LEAVE
7:  mov rax, [rsp + 8]
    LEAVE
8:  mov rax, r12
    LEAVE

# @once ... @endonce / @once('id') — once per render, keyed by the
# directive's place in its view file (Blade keys each compiled occurrence)
FN _bd_once
    ENTER
    mov rbx, rdi
    mov r12, rsi
    LA rax, _dir_tok
    mov rdi, [rax + DT_ARGS]
    mov rsi, [rax + DT_ALEN]
    test rdi, rdi
    jz 1f
    call _blade_eval
    TOSTR
    mov rdi, rax
    mov rsi, rdx
    call _once_first_id
    jmp 2f
1:  mov rdi, rbx
    call _once_first_at
2:  test rax, rax
    jz 5f
    mov rdi, r12
    call _tok_next
    LEAVE
5:  LA rax, _dir_tok                    # rendered before: skip the block
    mov rdi, [rax + DT_AFTER]
    mov rsi, r12
    call _skip_past_block
    LEAVE

# @checked(c) @selected(c) @disabled(c) @readonly(c) @required(c)
FN _bd_attr
    ENTER
    mov r12, rsi
    LA rax, _dir_tok
    mov r13, [rax + DT_ENTRY]
    mov rdi, [rax + DT_ARGS]
    mov rsi, [rax + DT_ALEN]
    test rdi, rdi
    jz 8f
    call _blade_eval
    TRUTHY
    test rax, rax
    jz 8f
    mov rdi, [r13 + DIR_NAME]
    call _echo_cstr
8:  mov rdi, r12
    call _tok_next
    LEAVE

# @class([...]) => class="..." (Arr::toCssClasses)
FN _bd_class
    xor edx, edx
    jmp _css_list

# @style([...]) => style="...;" (Arr::toCssStyles)
FN _bd_style
    mov edx, 1
    jmp _css_list

# cursor _css_list(at, end, is_style). Int keys always contribute their
# value, string keys contribute themselves when their value is truthy.
# Compiles to attr="<?php echo ...; ?>", so no newline is eaten.
#   rbx after, r12 is_style, r13 first, r14 entry, r15 entries left,
#   [rsp] the value
FN _css_list
    ENTER 32
    mov r12, rdx
    LA rax, _dir_tok
    mov rbx, [rax + DT_AFTER]
    mov rdi, [rax + DT_ARGS]
    mov rsi, [rax + DT_ALEN]
    test rdi, rdi
    jz 9f
    call _blade_eval
    mov [rsp], rax
    mov [rsp + 8], rdx
    mov [rsp + 16], rcx
    LA rdi, l_class_open
    test r12, r12
    jz 1f
    LA rdi, l_style_open
1:  call _echo_cstr
    mov r13d, 1                         # first item
    cmp qword ptr [rsp], V_ARRAY
    jne 20f
    mov rax, [rsp + 8]
    mov r14, [rax + ARR_ENTRIES]
    mov r15, [rax + ARR_COUNT]
3:  test r15, r15
    jz 8f
    mov rdi, [r14 + ENT_VAL + SLOT_T]
    mov rsi, [r14 + ENT_VAL + SLOT_A]
    mov rdx, [r14 + ENT_VAL + SLOT_B]
    cmp qword ptr [r14 + ENT_KEY + SLOT_T], V_INT
    jne 4f
    call _val_to_str
    mov rdi, rax
    mov rsi, rdx
    jmp 5f
4:  call _val_truthy
    test rax, rax
    jz 6f
    mov rdi, [r14 + ENT_KEY + SLOT_A]
    mov rsi, [r14 + ENT_KEY + SLOT_B]
5:  mov rdx, r12
    mov rcx, r13
    call _css_item
    xor r13d, r13d
6:  add r14, ENT_SIZE
    dec r15
    jmp 3b
20: mov rax, [rsp]                      # Arr::wrap: null => [], x => [x]
    cmp rax, V_NULL
    je 8f
    cmp rax, -1
    je 8f
    mov rdi, rax
    mov rsi, [rsp + 8]
    mov rdx, [rsp + 16]
    call _val_to_str
    mov rdi, rax
    mov rsi, rdx
    mov rdx, r12
    mov rcx, r13
    call _css_item
8:  LA rdi, l_dquote
    call _echo_cstr
9:  mov rax, rbx
    LEAVE

# void _css_item(ptr, len, is_style, first) — " " between items; a style
# gets its trailing ';'s replaced by one
FN _css_item
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test rcx, rcx
    jnz 1f
    LSTR rdi, " "
    call _echo_cstr
1:  test r13, r13
    jz 3f
2:  test r12, r12
    jz 3f
    cmp byte ptr [rbx + r12 - 1], 59
    jne 3f
    dec r12
    jmp 2b
3:  mov rdi, rbx
    mov rsi, r12
    call _echo
    test r13, r13
    jz 9f
    LSTR rdi, ";"
    call _echo_cstr
9:  LEAVE

# @json(x) — compiles to json_encode(parts...) after a plain explode(',')
# of the arguments: one part gets JSON_HEX_TAG|APOS|AMP|QUOT; with commas
# the parts are re-joined as the call's arguments (so an array literal
# with commas ends up with flags 512, or none: default escaping).
#   r12 end, r13/r14 args, rbx first comma, r15 bytes to copy,
#   [rsp] buffer, [rsp+8] append ",512"?
FN _bd_json
    ENTER 16
    mov r12, rsi
    LA rax, _dir_tok
    mov r13, [rax + DT_ARGS]
    mov r14, [rax + DT_ALEN]
    test r13, r13
    jz 9f
    mov rdi, r13
    mov rsi, r14
    mov edx, 44
    call _mem_chr
    test rax, rax
    jns 5f
    mov rdi, r13                        # no comma
    mov rsi, r14
    call _blade_eval
    cmp rax, -1
    je 9f
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _val_json
    mov rdi, rax
    mov rsi, rdx
    call _json_hex
    mov rdi, rax
    mov rsi, rdx
    call _echo
    jmp 9f
5:  mov rbx, rax                        # first comma
    lea rdi, [r13 + rbx + 1]
    mov rsi, r14
    sub rsi, rbx
    dec rsi
    mov edx, 44
    call _mem_chr
    mov qword ptr [rsp + 8], 0
    test rax, rax
    jns 6f
    mov r15, r14                        # two parts: json_encode(p0, p1, 512)
    mov qword ptr [rsp + 8], 1
    jmp 7f
6:  lea r15, [rbx + rax + 2]            # start of the third part
    lea rdi, [r13 + r15]
    mov rsi, r14
    sub rsi, r15
    mov edx, 44
    call _mem_chr
    lea rcx, [r15 + rax]                # a 4th part is dropped
    mov rdx, r14
    test rax, rax
    cmovns rdx, rcx
    mov r15, rdx
7:  lea rdi, [r15 + 20]
    call _arena_alloc
    test rax, rax
    jz 9f
    mov [rsp], rax
    mov rdi, rax
    LSTR rsi, "json_encode("
    call _buf_cstr
    mov rdi, rax
    mov rsi, r13
    mov rdx, r15
    call _mem_copy
    cmp qword ptr [rsp + 8], 0
    je 71f
    mov rdi, rax
    LSTR rsi, ",512"
    call _buf_cstr
71: mov rdi, rax
    LSTR rsi, ")"
    call _buf_cstr
    mov rdi, [rsp]
    mov rsi, rax
    sub rsi, rdi
    call _blade_eval
    cmp rax, -1
    je 9f
    TOSTR
    mov rdi, rax
    mov rsi, rdx
    call _echo
9:  mov rdi, r12
    call _tok_next
    LEAVE

# (ptr, len) _json_hex(ptr, len) — JSON_HEX_TAG|APOS|AMP|QUOT applied to
# json_encode output: < > ' & and \" become < > ' & "
FN _json_hex
    ENTER
    mov rbx, rdi
    mov r12, rsi
    lea rdi, [rsi + rsi * 2]
    add rdi, rdi
    inc rdi
    call _arena_alloc
    test rax, rax
    jz 9f
    mov r13, rax
    mov r14, rax
    add r12, rbx                        # end
    LA r15, l_json_hex
1:  cmp rbx, r12
    jae 8f
    movzx eax, byte ptr [rbx]
    inc rbx
    cmp eax, 92
    jne 3f
    cmp rbx, r12                        # an escape: copy the pair, but \" => "
    jae 2f
    movzx ecx, byte ptr [rbx]
    inc rbx
    cmp ecx, 34
    jne 11f
    xor edx, edx
    jmp 5f
11: mov [r14], al
    mov [r14 + 1], cl
    add r14, 2
    jmp 1b
2:  mov [r14], al
    inc r14
    jmp 1b
3:  mov edx, 6
    cmp eax, 38                         # &
    je 5f
    mov edx, 12
    cmp eax, 39                         # '
    je 5f
    mov edx, 18
    cmp eax, 60                         # <
    je 5f
    mov edx, 24
    cmp eax, 62                         # >
    je 5f
    mov [r14], al
    inc r14
    jmp 1b
5:  add rdx, r15
    mov ecx, [rdx]
    mov [r14], ecx
    movzx ecx, word ptr [rdx + 4]
    mov [r14 + 4], cx
    add r14, 6
    jmp 1b
8:  mov rax, r13
    mov rdx, r14
    sub rdx, r13
    LEAVE
9:  mov rax, rbx                        # out of memory: unchanged
    mov rdx, r12
    LEAVE

# @php(expr) — evaluate, discard. @php ... @endphp — run the statements.
FN _bd_php
    ENTER
    mov rbx, rdi
    mov r12, rsi
    LA rax, _dir_tok
    mov r13, [rax + DT_AFTER]
    mov rdi, [rax + DT_ARGS]
    mov rsi, [rax + DT_ALEN]
    test rdi, rdi
    jz 2f
    call _blade_eval
    mov rdi, r12
    call _tok_next
    LEAVE
2:  mov rdi, r13
    mov rsi, r12
    sub rsi, r13
    LSTR rdx, "@endphp"
    call _mem_find_cstr
    test rax, rax
    js 8f
    mov r14, rax
    mov rdi, r13
    mov rsi, r14
    call _blade_exec
    lea rdi, [r13 + r14 + 7]
    mov rsi, r12
    call _skip_nl
    LEAVE
8:  mov rdi, rbx                        # no @endphp: plain text
    call _bd_literal
    LEAVE

# cursor _bd_literal(at) — print the '@' as text
FN _bd_literal
    ENTER
    mov rbx, rdi
    mov esi, 1
    call _echo
    lea rax, [rbx + 1]
    LEAVE

# @verbatim ... @endverbatim => the contents, raw
FN _bd_verbatim
    ENTER
    mov rbx, rdi
    mov r12, rsi
    lea r13, [rbx + 9]
    mov rdi, r13
    mov rsi, r12
    sub rsi, r13
    LSTR rdx, "@endverbatim"
    call _mem_find_cstr
    test rax, rax
    js 8f
    mov r14, rax
    mov rdi, r13
    mov rsi, r14
    call _echo
    lea rax, [r13 + r14 + 12]
    LEAVE
8:  mov rax, r12
    LEAVE

# --- directive arguments ---------------------------------------------------
# ARR* _dir_args() — the directive's (...) evaluated as a PHP argument list
# (the array literal "[args]"); 0 without arguments or on error
FN _dir_args
    ENTER
    LA rax, _dir_tok
    mov rbx, [rax + DT_ARGS]
    mov r12, [rax + DT_ALEN]
    test rbx, rbx
    jz 8f
    lea rdi, [r12 + 2]
    call _arena_alloc
    test rax, rax
    jz 8f
    mov r13, rax
    mov byte ptr [rax], 91
    lea rdi, [rax + 1]
    mov rsi, rbx
    mov rdx, r12
    call _mem_copy
    mov byte ptr [rax], 93
    mov rdi, r13
    lea rsi, [r12 + 2]
    call _blade_eval
    cmp rax, V_ARRAY
    jne 8f
    mov rax, rdx
    LEAVE
8:  xor eax, eax
    LEAVE

# (t, a, b) _arg(ARR*, i) — argument i, V_NULL when missing
FN _arg
    test rdi, rdi
    jz 8f
    cmp rsi, [rdi + ARR_COUNT]
    jae 8f
    imul rsi, rsi, ENT_SIZE
    add rsi, [rdi + ARR_ENTRIES]
    mov rax, [rsi + ENT_VAL + SLOT_T]
    mov rdx, [rsi + ENT_VAL + SLOT_A]
    mov rcx, [rsi + ENT_VAL + SLOT_B]
    ret
8:  mov eax, V_NULL
    xor edx, edx
    xor ecx, ecx
    ret

# (ptr, len) _arg_str(ARR*, i) — argument i as a string
FN _arg_str
    sub rsp, 8
    call _arg
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _val_to_str
    add rsp, 8
    ret

# ARR* _arg_arr(ARR*, i) — argument i if it is an array, else 0
FN _arg_arr
    sub rsp, 8
    call _arg
    add rsp, 8
    cmp rax, V_ARRAY
    mov rax, rdx
    je 1f
    xor eax, eax
1:  ret

# void _echo_value_e(t, a, b) — e(): escaped unless Htmlable
FN _echo_value_e
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    call _val_is_htmlable
    mov r14, rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    test r14, r14
    jz 1f
    call _val_to_str
    mov rdi, rax
    mov rsi, rdx
    call _echo
    LEAVE
1:  call _val_to_str
    mov rdi, rax
    mov rsi, rdx
    call _echo_e
    LEAVE

# cursor _skip_past_block(after, end) — an untaken block: past its closing
# directive and the newline after it
FN _skip_past_block
    ENTER
    mov r12, rsi
    call _dir_skip_block
    test rax, rax
    jz 8f
    mov rdi, r12
    call _tok_next
    LEAVE
8:  mov rax, r12
    LEAVE

# handler prologue/epilogue: rbx = after the directive, r12 = end.
# DIR_BEGIN keeps rdi (at), rdx and rcx.
.macro DIR_BEGIN locals=0
    ENTER \locals
    mov r12, rsi
    LA rax, _dir_tok
    mov rbx, [rax + DT_AFTER]
.endm
.macro DIR_END_NL
    mov rdi, rbx
    mov rsi, r12
    call _skip_nl
    LEAVE
.endm

# --- layouts -------------------------------------------------------------------
# @extends('layout') — compiles to nothing here (so the newline stays) and
# to a footer that renders the layout once this view is done
FN _bd_extends
    LA rcx, _dir_tok
    mov r8, [rcx + DT_ARGS]
    mov r9, [rcx + DT_ALEN]
    mov rax, [rcx + DT_AFTER]
    test r8, r8
    jz 1f
    STG r8, _pending_ext
    STG r9, _pending_ext+8
1:  ret

# @section('name') ... / @section('name', 'content')
FN _bd_section
    DIR_BEGIN 16
    call _dir_args
    test rax, rax
    jz 9f
    mov r13, rax
    mov rdi, rax
    xor esi, esi
    call _arg_str
    mov r14, rax
    mov r15, rdx
    cmp qword ptr [r13 + ARR_COUNT], 2
    jae 2f
    mov rdi, r14
    mov rsi, r15
    call _cap_begin
    jmp 9f
2:  LDG rax, _res_len                   # extendSection(name, e(content))
    mov [rsp], rax
    mov rdi, r13
    mov esi, 1
    call _arg
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _echo_value_e
    mov rdi, [rsp]
    call _capture_from
    mov rcx, rdx
    mov rdx, rax
    mov rdi, r14
    mov rsi, r15
    call _section_extend
9:  DIR_END_NL

# @endsection / @stop
FN _bd_endsection
    DIR_BEGIN
    call _cap_end
    test rax, rax
    jz 9f
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    mov rcx, r8
    call _section_extend
9:  DIR_END_NL

# @show — end the section and yield it at once
FN _bd_show
    DIR_BEGIN
    call _cap_end
    test rax, rax
    jz 9f
    mov r13, rax
    mov r14, rdx
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    mov rcx, r8
    call _section_extend
    mov rdi, r13
    mov rsi, r14
    call _section_yield
    test rcx, rcx
    jz 9f
    mov rdi, rax
    mov rsi, rdx
    call _echo
9:  DIR_END_NL

# @append
FN _bd_append
    DIR_BEGIN
    call _cap_end
    test rax, rax
    jz 9f
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    mov rcx, r8
    mov r8d, 1
    call _section_set
9:  DIR_END_NL

# @overwrite
FN _bd_overwrite
    DIR_BEGIN
    call _cap_end
    test rax, rax
    jz 9f
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    mov rcx, r8
    xor r8d, r8d
    call _section_set
9:  DIR_END_NL

# @parent — the placeholder of the section being captured
FN _bd_parent
    DIR_BEGIN
    LDG rax, _cap_top
    test rax, rax
    jz 9f
    dec rax
    imul rax, rax, 24
    LA rcx, _cap_stack
    add rcx, rax
    mov rdi, [rcx]
    mov rsi, [rcx + 8]
    call _parent_placeholder
    mov rdi, rax
    mov rsi, rdx
    call _echo
9:  DIR_END_NL

# @yield('name') / @yield('name', 'default') — the default is escaped
FN _bd_yield
    DIR_BEGIN
    call _dir_args
    test rax, rax
    jz 9f
    mov r13, rax
    mov rdi, rax
    xor esi, esi
    call _arg_str
    mov rdi, rax
    mov rsi, rdx
    call _section_yield
    test rcx, rcx
    jz 3f
    mov rdi, rax
    mov rsi, rdx
    call _echo
    jmp 9f
3:  mov rdi, r13
    mov esi, 1
    call _arg
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _echo_value_e
9:  DIR_END_NL

# @hasSection('name') / @sectionMissing('name') ... @endif:
# ! empty(trim(yieldContent('name')))
FN _bd_has_section
    xor edx, edx
    jmp _section_cond
FN _bd_section_missing
    mov edx, 1
    jmp _section_cond
FN _section_cond
    ENTER
    mov r12, rsi
    mov r13, rdx
    call _dir_args
    mov rdi, rax
    xor esi, esi
    call _arg_str
    mov rdi, rax
    mov rsi, rdx
    call _section_yield
    test rcx, rcx
    jnz 1f
    xor eax, eax
    xor edx, edx
1:  mov rdi, rax
    mov rsi, rdx
    call _trim
    mov edi, V_STR
    mov rsi, rax
    call _val_truthy
    xor rax, r13
    mov rdi, rax
    mov rsi, r12
    call _if_tail
    LEAVE

# --- stacks --------------------------------------------------------------------
# @push('stack') / @prepend('stack') ... ; @push('stack', 'content')
FN _bd_push
    xor edx, edx
    jmp _push_open
FN _bd_prepend
    mov edx, 1
    jmp _push_open
FN _push_open
    DIR_BEGIN 16
    mov [rsp], rdx
    call _dir_args
    test rax, rax
    jz 9f
    mov r13, rax
    mov rdi, rax
    xor esi, esi
    call _arg_str
    mov r14, rax
    mov r15, rdx
    cmp qword ptr [r13 + ARR_COUNT], 2
    jae 2f
    mov rdi, r14
    mov rsi, r15
    call _cap_begin
    jmp 9f
2:  mov rdi, r13
    mov esi, 1
    call _arg_str
    mov rcx, rdx
    mov rdx, rax
    mov rdi, r14
    mov rsi, r15
    mov r8, [rsp]
    call _stack_extend
9:  DIR_END_NL

# @endpush @endPushOnce @endPushIf / @endprepend @endPrependOnce
FN _bd_endpush
    xor edx, edx
    jmp _push_close
FN _bd_endprepend
    mov edx, 1
    jmp _push_close
FN _push_close
    DIR_BEGIN
    mov r13, rdx
    call _cap_end
    test rax, rax
    jz 9f
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    mov rcx, r8
    mov r8, r13
    call _stack_extend
9:  DIR_END_NL

# @pushOnce('stack') / @prependOnce('stack') / ('stack', 'id') — the closing
# directive decides push or prepend, as in Blade
FN _bd_push_once
    DIR_BEGIN
    mov r13, rdi
    call _dir_args
    test rax, rax
    jz 9f
    mov r14, rax
    cmp qword ptr [r14 + ARR_COUNT], 2
    jae 1f
    mov rdi, r13
    call _once_first_at
    jmp 2f
1:  mov rdi, r14
    mov esi, 1
    call _arg_str
    mov rdi, rax
    mov rsi, rdx
    call _once_first_id
2:  test rax, rax
    jz 5f
    mov rdi, r14
    xor esi, esi
    call _arg_str
    mov rdi, rax
    mov rsi, rdx
    call _cap_begin
9:  DIR_END_NL
5:  mov rdi, rbx
    mov rsi, r12
    call _skip_past_block
    LEAVE

# @pushIf(cond, 'stack') ... @endPushIf
FN _bd_push_if
    DIR_BEGIN
    call _dir_args
    test rax, rax
    jz 5f
    mov r14, rax
    mov rdi, rax
    xor esi, esi
    call _arg
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _val_truthy
    test rax, rax
    jz 5f
    mov rdi, r14
    mov esi, 1
    call _arg_str
    mov rdi, rax
    mov rsi, rdx
    call _cap_begin
    DIR_END_NL
5:  mov rdi, rbx
    mov rsi, r12
    call _skip_past_block
    LEAVE

# @stack('name') / @stack('name', 'default')
FN _bd_stack
    DIR_BEGIN
    call _dir_args
    test rax, rax
    jz 9f
    mov r13, rax
    mov rdi, rax
    xor esi, esi
    call _arg_str
    mov rdi, rax
    mov rsi, rdx
    call _stack_yield
    test rax, rax
    jnz 9f
    mov rdi, r13
    mov esi, 1
    call _arg_str
    mov rdi, rax
    mov rsi, rdx
    call _echo
9:  DIR_END_NL

# --- includes ------------------------------------------------------------------
# bool _include(name_ptr, name_len, data_ARR, isolated) — render a view in a
# frame of its own: our variables (or only the shared ones, when isolated)
# plus the data array's string keys
FN _include
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    call _view_load
    test rax, rax
    jz 8f
    mov r15, rax
    mov [rsp], rdx
    test r14, r14
    jz 1f
    call _view_frame_push_isolated
    jmp 2f
1:  call _view_frame_push
    mov rdx, -1
2:  mov [rsp + 8], rax
    mov [rsp + 16], rdx
    mov rdi, r13
    call _bind_data
    mov rdi, r15
    mov rsi, [rsp]
    call _render_file
    mov rdi, [rsp + 8]
    mov rsi, [rsp + 16]
    cmp rsi, -1
    je 3f
    call _view_frame_pop_isolated
    jmp 4f
3:  call _view_frame_pop
4:  mov eax, 1
    LEAVE
8:  xor eax, eax
    LEAVE

# void _bind_data(ARR*) — each string key becomes a variable of this frame
FN _bind_data
    ENTER
    test rdi, rdi
    jz 9f
    mov rbx, rdi
    xor r12d, r12d
1:  cmp r12, [rbx + ARR_COUNT]
    jae 9f
    imul r13, r12, ENT_SIZE
    add r13, [rbx + ARR_ENTRIES]
    inc r12
    cmp qword ptr [r13 + ENT_KEY + SLOT_T], V_STR
    jne 1b
    mov rdi, [r13 + ENT_KEY + SLOT_A]
    mov rsi, [r13 + ENT_KEY + SLOT_B]
    call _var_slot
    mov rcx, [r13 + ENT_VAL + SLOT_T]
    mov rdx, [r13 + ENT_VAL + SLOT_A]
    mov rsi, [r13 + ENT_VAL + SLOT_B]
    mov [rax], rcx
    mov [rax + 8], rdx
    mov [rax + 16], rsi
    cmp rcx, V_ARRAY
    jne 1b
    mov qword ptr [rdx + ARR_OWNER], 0
    jmp 1b
9:  LEAVE

# @include('view', [data]) / @includeIf('view', [data])
FN _bd_include
    DIR_BEGIN
    call _dir_args
    test rax, rax
    jz 9f
    mov r13, rax
    mov rdi, rax
    xor esi, esi
    call _arg_str
    mov r14, rax
    mov r15, rdx
    mov rdi, r13
    mov esi, 1
    call _arg_arr
    mov rdx, rax
    mov rdi, r14
    mov rsi, r15
    xor ecx, ecx
    call _include
9:  DIR_END_NL

# @includeWhen(cond, 'view', [data]) / @includeUnless(cond, ...)
FN _bd_include_when
    xor edx, edx
    jmp _include_cond
FN _bd_include_unless
    mov edx, 1
    jmp _include_cond
FN _include_cond
    DIR_BEGIN 16
    mov [rsp], rdx
    call _dir_args
    test rax, rax
    jz 9f
    mov r13, rax
    mov rdi, rax
    xor esi, esi
    call _arg
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _val_truthy
    xor rax, [rsp]
    test rax, rax
    jz 9f
    mov rdi, r13
    mov esi, 1
    call _arg_str
    mov r14, rax
    mov r15, rdx
    mov rdi, r13
    mov esi, 2
    call _arg_arr
    mov rdx, rax
    mov rdi, r14
    mov rsi, r15
    xor ecx, ecx
    call _include
9:  DIR_END_NL

# @includeFirst(['a', 'b'], [data]) — the first view that exists
FN _bd_include_first
    DIR_BEGIN 16
    call _dir_args
    test rax, rax
    jz 9f
    mov r13, rax
    mov rdi, rax
    xor esi, esi
    call _arg_arr
    test rax, rax
    jz 9f
    mov r14, rax
    xor r15d, r15d
1:  cmp r15, [r14 + ARR_COUNT]
    jae 9f
    imul rax, r15, ENT_SIZE
    add rax, [r14 + ARR_ENTRIES]
    inc r15
    mov rdi, [rax + ENT_VAL + SLOT_T]
    mov rsi, [rax + ENT_VAL + SLOT_A]
    mov rdx, [rax + ENT_VAL + SLOT_B]
    call _val_to_str
    mov [rsp], rax
    mov [rsp + 8], rdx
    mov rdi, rax
    mov rsi, rdx
    call _view_exists
    test rax, rax
    jz 1b
    mov rdi, r13
    mov esi, 1
    call _arg_arr
    mov rdx, rax
    mov rdi, [rsp]
    mov rsi, [rsp + 8]
    xor ecx, ecx
    call _include
9:  DIR_END_NL

# @each('view', $items, 'item', 'empty') — renderEach(): every item alone
# with $key and the item variable (plus shared data); 'empty' is a view, or
# "raw|text"
FN _bd_each
    DIR_BEGIN 64
    call _dir_args
    test rax, rax
    jz 9f
    mov r13, rax
    mov rdi, rax
    xor esi, esi
    call _arg_str
    mov [rsp], rax                      # view
    mov [rsp + 8], rdx
    mov rdi, r13
    mov esi, 2
    call _arg_str
    mov [rsp + 16], rax                 # item variable
    mov [rsp + 24], rdx
    mov rdi, r13
    mov esi, 1
    call _arg
    mov r14, rax                        # collection: type, a
    mov r15, rdx
    xor eax, eax
    cmp r14, V_ARRAY
    jne 1f
    mov rax, [r15 + ARR_COUNT]
1:  cmp r14, V_TABLE
    jne 2f
    mov rax, [r15 + COLL_COUNT]
2:  test rax, rax
    jz 6f
    mov qword ptr [rsp + 32], 0
3:  xor eax, eax                        # (the count again: arrays may move)
    cmp r14, V_ARRAY
    jne 31f
    mov rax, [r15 + ARR_COUNT]
31: cmp r14, V_TABLE
    jne 32f
    mov rax, [r15 + COLL_COUNT]
32: cmp [rsp + 32], rax
    jae 9f
    call _view_frame_push_isolated
    mov [rsp + 40], rax
    mov [rsp + 48], rdx
    mov rdi, r14
    mov rsi, r15
    mov rdx, [rsp + 32]
    mov rcx, [rsp + 16]
    mov r8, [rsp + 24]
    call _each_bind
    mov rdi, [rsp]
    mov rsi, [rsp + 8]
    call _view_load
    test rax, rax
    jz 4f
    mov rdi, rax
    mov rsi, rdx
    call _render_file
4:  mov rdi, [rsp + 40]
    mov rsi, [rsp + 48]
    call _view_frame_pop_isolated
    inc qword ptr [rsp + 32]
    jmp 3b
6:  mov rdi, r13                        # no items: the empty view / raw text
    mov esi, 3
    call _arg
    test rax, rax                       # V_NULL: none given
    jz 9f
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _val_to_str
    mov [rsp], rax
    mov [rsp + 8], rdx
    mov rdi, rax
    mov rsi, rdx
    LSTR rdx, "raw|"
    call _slice_starts_cstr
    test rax, rax
    jz 7f
    mov rdi, [rsp]
    add rdi, 4
    mov rsi, [rsp + 8]
    sub rsi, 4
    call _echo
    jmp 9f
7:  mov rdi, [rsp]
    mov rsi, [rsp + 8]
    xor edx, edx
    mov ecx, 1
    call _include
9:  DIR_END_NL

# void _each_bind(coll_t, coll_a, index, name_ptr, name_len) — $key and the
# item variable for @each
FN _each_bind
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    LSTR rdi, "key"
    mov esi, 3
    call _var_slot
    mov [rsp], rax
    cmp rbx, V_TABLE
    je 5f
    imul rcx, r13, ENT_SIZE
    add rcx, [r12 + ARR_ENTRIES]
    mov [rsp + 8], rcx
    mov rdx, [rcx + ENT_KEY]
    mov [rax], rdx
    mov rdx, [rcx + ENT_KEY + 8]
    mov [rax + 8], rdx
    mov rdx, [rcx + ENT_KEY + 16]
    mov [rax + 16], rdx
    mov rdi, r14
    mov rsi, r15
    call _var_slot
    mov rcx, [rsp + 8]
    mov rdx, [rcx + ENT_VAL]
    mov rsi, [rcx + ENT_VAL + 8]
    mov rdi, [rcx + ENT_VAL + 16]
    mov [rax], rdx
    mov [rax + 8], rsi
    mov [rax + 16], rdi
    cmp rdx, V_ARRAY
    jne 9f
    mov qword ptr [rsi + ARR_OWNER], 0
    jmp 9f
5:  mov qword ptr [rax], V_INT
    mov [rax + 8], r13
    mov qword ptr [rax + 16], 0
    mov rdi, r14
    mov rsi, r15
    call _var_slot
    mov rcx, [r12 + COLL_NFIELDS]
    imul rcx, r13
    shl rcx, 3
    add rcx, [r12 + COLL_ROWS]
    mov qword ptr [rax], V_ROW
    mov [rax + 8], r12
    mov [rax + 16], rcx
9:  LEAVE

SECTION_CSTRING
l_class_open: .asciz "class=\""
l_style_open: .asciz "style=\""
l_dquote:     .asciz "\""
l_json_hex:   .asciz "\\u0022\\u0026\\u0027\\u003C\\u003E"
SECTION_TEXT

# ---------------------------------------------------------------------------
#  Whitespace, the way compiled Blade behaves
# ---------------------------------------------------------------------------
# ptr _skip_nl(ptr, end) — step over one "\n" or "\r\n". A statement directive
# compiles to <?php ... ?>, and PHP swallows the newline right after "?>".
FN _skip_nl
    mov rax, rdi
    cmp rax, rsi
    jae 9f
    cmp byte ptr [rax], 10
    jne 1f
    inc rax
    ret
1:  cmp byte ptr [rax], 13
    jne 9f
    lea rcx, [rax + 1]
    cmp rcx, rsi
    jae 9f
    cmp byte ptr [rcx], 10
    jne 9f
    add rax, 2
9:  ret

# void _response_ltrim_from(start) — ltrim() the body written since offset
# `start` (" \t\n\r\0\x0B", PHP's default), as PhpEngine does to every view.
FN _response_ltrim_from
    mov r8, qword ptr [rip + _res_len]
    LA r9, _res_body
    lea rsi, [r9 + rdi]                     # region start (write cursor)
    lea r10, [r9 + r8]                      # body end
    mov rdx, rsi                            # scan cursor
1:  cmp rdx, r10
    jae 2f
    movzx eax, byte ptr [rdx]
    cmp eax, 32
    je 3f
    test eax, eax
    je 3f
    cmp eax, 13
    je 3f
    lea ecx, [rax - 9]                      # \t \n \v
    cmp ecx, 2
    jbe 3f
    jmp 2f
3:  inc rdx
    jmp 1b
2:  mov rcx, rdx
    sub rcx, rsi                            # bytes to drop
    jz 9f
    sub r8, rcx
    mov qword ptr [rip + _res_len], r8
4:  cmp rdx, r10
    jae 9f
    movzx eax, byte ptr [rdx]
    mov byte ptr [rsi], al
    inc rdx
    inc rsi
    jmp 4b
9:  ret
