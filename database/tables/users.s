// ============================================================================
//  database/tables/users.s — the "users" table behind the demo login
//  (framework/Auth/Guard.<arch>.s). Pure data, shared by every architecture.
//
//  DEMO ONLY: the password is stored in plain text and compared in constant
//  time. A real application stores bcrypt/argon2 hashes.
//      email: demo@example.com   password: password
// ============================================================================
.include "laravel.inc"
.include "database/schema.inc"

SECTION_CSTRING
uf_id:     .asciz "id"
uf_name:   .asciz "name"
uf_email:  .asciz "email"

u1_id:     .asciz "1"
u1_name:   .asciz "Demo User"
u1_email:  .asciz "demo@example.com"
u1_pass:   .asciz "password"

SECTION_CONST
.p2align 3
_user_fields:
    .quad uf_id, uf_name, uf_email
_user_rows:
    .quad u1_id, u1_name, u1_email

.globl _User_table, _user_passwords
_User_table:
    .quad 1, USER_FIELDS, _user_fields, _user_rows
_user_passwords:
    .quad u1_pass
