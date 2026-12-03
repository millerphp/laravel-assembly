// ============================================================================
//  App\Providers\AppServiceProvider — bootstrap any application services.
//  Called once by the framework before the server starts.
// ============================================================================
.include "laravel.inc"

FN _AppServiceProvider_boot
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _GuestbookEntry_boot
    ldp x29, x30, [sp], #16
    ret
