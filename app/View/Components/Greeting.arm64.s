// ============================================================================
//  App\View\Components\Greeting — <x-greeting name="Ada" class="..."/>
//
//      class Greeting extends Component
//      {
//          public string $greeting;
//
//          public function __construct(public string $name = 'world')
//          {
//              $this->greeting = 'Hello, '.$name.'!';
//          }
//
//          public function render() { return 'components.greeting'; }
//      }
// ============================================================================
.include "laravel.inc"

// view_cstr _Component_Greeting(data ARR) — bind $name and $greeting
FN _Component_Greeting
    ENTER
    mov x19, x0
    LSTR x20, "world"               // $name = 'world'
    mov x21, #5
    mov x0, x19
    mov x1, #V_STR
    mov x2, x20
    mov x3, x21
    LSTR x2, "name"
    mov x3, #4
    bl _arr_find
    cbz x0, 1f
    ldr x9, [x0, #SLOT_T]
    ldr x1, [x0, #SLOT_A]
    ldr x2, [x0, #SLOT_B]
    mov x0, x9
    bl _val_to_str
    mov x20, x0
    mov x21, x1
1:  LSTR x0, "name"
    mov x1, x20
    mov x2, x21
    bl _view_with
    LSTR x0, "Hello, "              // $this->greeting = 'Hello, '.$name.'!'
    mov x1, #7
    mov x2, x20
    mov x3, x21
    bl _cm_concat
    LSTR x2, "!"
    mov x3, #1
    bl _cm_concat
    mov x2, x1
    mov x1, x0
    LSTR x0, "greeting"
    bl _view_with
    LSTR x0, "components.greeting"
    LEAVE
