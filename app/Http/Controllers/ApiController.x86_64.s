# ============================================================================
#  App\Http\Controllers\ApiController — JSON responses
# ============================================================================
.include "laravel.inc"

# GET /api/posts   — PostResource::collection(Post::all())
FN _ApiController_posts
    ENTER 16                                # [rsp] = current row
    call _response_json
    LA rdi, j_data_open
    call _echo_cstr
    call _Post_all
    mov rbx, rax
    mov r12, qword ptr [rbx + COLL_COUNT]
    mov r13, qword ptr [rbx + COLL_ROWS]
    mov r14, qword ptr [rbx + COLL_NFIELDS]
    xor r15d, r15d
1:  cmp r15, r12
    jae 3f
    test r15, r15
    jz 2f
    LSTR rdi, ","
    call _echo_cstr
2:  mov rax, r15
    imul rax, r14
    lea rax, [r13 + rax * 8]                # row
    mov qword ptr [rsp], rax
    LA rdi, j_id
    call _echo_cstr
    mov rax, qword ptr [rsp]
    mov rdi, qword ptr [rax]
    call _echo_cstr
    LA rdi, j_slug
    call _echo_cstr
    mov rax, qword ptr [rsp]
    mov rdi, qword ptr [rax + 8]
    call _echo_json_cstr
    LA rdi, j_title
    call _echo_cstr
    mov rax, qword ptr [rsp]
    mov rdi, qword ptr [rax + 16]
    call _echo_json_cstr
    LA rdi, j_author
    call _echo_cstr
    mov rax, qword ptr [rsp]
    mov rdi, qword ptr [rax + 24]
    call _echo_json_cstr
    LA rdi, j_date
    call _echo_cstr
    mov rax, qword ptr [rsp]
    mov rdi, qword ptr [rax + 32]
    call _echo_json_cstr
    LA rdi, j_url
    call _echo_cstr
    mov rax, qword ptr [rsp]
    mov rdi, qword ptr [rax + 8]
    call _echo_cstr
    LA rdi, j_obj_close
    call _echo_cstr
    inc r15
    jmp 1b
3:  LA rdi, j_meta
    call _echo_cstr
    mov rdi, r12
    call _echo_uint
    LSTR rdi, "}}"
    call _echo_cstr
    LEAVE

# GET /api/status
FN _ApiController_status
    ENTER
    call _response_json
    LA rdi, j_status_app
    call _echo_cstr
    LSTR rdi, "APP_NAME"
    LSTR rsi, "Laravel"
    call _env_or
    mov rdi, rax
    mov rsi, rdx
    call _echo_json
    LA rdi, j_status_rest
    call _echo_cstr
    LA rdi, _platform_os
    call _echo_json_cstr
    LA rdi, j_status_php
    call _echo_cstr
    LDG rdi, _requests_served
    inc rdi
    call _echo_uint
    LA rdi, j_status_uptime
    call _echo_cstr
    xor edi, edi
    call _time
    LDG rcx, _boot_time
    sub rax, rcx
    mov rdi, rax
    call _echo_uint
    LA rdi, j_status_routes
    call _echo_cstr
    LA rcx, _routes
    xor edi, edi
4:  mov rax, qword ptr [rcx]
    add rcx, ROUTE_SIZE
    test rax, rax
    jz 5f
    inc rdi
    jmp 4b
5:  call _echo_uint
    LSTR rdi, "}"
    call _echo_cstr
    LEAVE

SECTION_CSTRING
j_data_open:     .asciz "{\"data\":["
j_id:            .asciz "{\"id\":"
j_slug:          .asciz ",\"slug\":"
j_title:         .asciz ",\"title\":"
j_author:        .asciz ",\"author\":"
j_date:          .asciz ",\"published\":"
j_url:           .asciz ",\"url\":\"/posts/"
j_obj_close:     .asciz "\"}"
j_meta:          .asciz "],\"meta\":{\"count\":"
j_status_app:    .asciz "{\"app\":"
j_status_rest:   .asciz ",\"framework\":\"Laravel/Assembly\",\"version\":\"1.0.0\",\"arch\":\"x86_64\",\"os\":"
j_status_php:    .asciz ",\"php\":null,\"requests\":"
j_status_uptime: .asciz ",\"uptime_seconds\":"
j_status_routes: .asciz ",\"routes\":"
