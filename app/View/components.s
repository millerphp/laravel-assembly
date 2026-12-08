// ============================================================================
//  app/View/components.s — class-based Blade components (shared by every
//  target). Like App\View\Components\*: a tag <x-name ...> whose name is
//  listed here runs the handler (the component "class") instead of looking
//  for an anonymous view in resources/views/components.
//
//      BLADE_COMPONENT "tag-name", handler, "constructorParam,another"
//
//  Attributes named like a constructor parameter (camelCase) are passed to
//  the handler in its data array; all others land in $attributes. The handler
//  binds the public properties with _view_with_* and returns the view name.
//  Contract: framework/View/ENGINE.md (components)
// ============================================================================
.include "laravel.inc"

BLADE_COMPONENTS_BEGIN
BLADE_COMPONENT "greeting", _Component_Greeting, "name"
BLADE_COMPONENTS_END
