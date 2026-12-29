import Lake
open Lake DSL

package «rc-lean» where

@[default_target]
lean_lib Rc where
  roots := #[`Rc]
