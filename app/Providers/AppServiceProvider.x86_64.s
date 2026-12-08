# ============================================================================
#  App\Providers\AppServiceProvider — bootstrap any application services.
#  Called once by the framework before the server starts.
# ============================================================================
.include "laravel.inc"

FN _AppServiceProvider_boot
    sub rsp, 8
    call _GuestbookEntry_boot
    add rsp, 8
    ret
