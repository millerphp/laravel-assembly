# ============================================================================
#  App\View\Components\Greeting — <x-greeting name="Ada" class="..."/>
#
#      class Greeting extends Component
#      {
#          public string $greeting;
#
#          public function __construct(public string $name = 'world')
#          {
#              $this->greeting = 'Hello, '.$name.'!';
#          }
#
#          public function render() { return 'components.greeting'; }
#      }
# ============================================================================
.include "laravel.inc"

# view_cstr _Component_Greeting(data ARR) — bind $name and $greeting
FN _Component_Greeting
    ENTER
    mov rbx, rdi
    LSTR r12, "world"                       # $name = 'world'
    mov r13, 5
    mov rdi, rbx
    mov esi, V_STR
    LSTR rdx, "name"
    mov ecx, 4
    call _arr_find
    test rax, rax
    jz 1f
    mov rdi, [rax + SLOT_T]
    mov rsi, [rax + SLOT_A]
    mov rdx, [rax + SLOT_B]
    call _val_to_str
    mov r12, rax
    mov r13, rdx
1:  LSTR rdi, "name"
    mov rsi, r12
    mov rdx, r13
    call _view_with
    LSTR rdi, "Hello, "                     # $this->greeting = 'Hello, '.$name.'!'
    mov esi, 7
    mov rdx, r12
    mov rcx, r13
    call _cm_concat
    mov rdi, rax
    mov rsi, rdx
    LSTR rdx, "!"
    mov ecx, 1
    call _cm_concat
    mov rsi, rax
    LSTR rdi, "greeting"
    call _view_with
    LSTR rax, "components.greeting"
    LEAVE
