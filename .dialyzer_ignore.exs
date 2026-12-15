# Solve.Controller generates the GenServer `handle_info/2` and invokes our
# handler, which follows Solve's convention of returning the next state map
# rather than a `{:noreply, _}` tuple. Dialyzer reads our spec/return against the
# GenServer callback and reports a mismatch; it is correct at runtime under Solve.
#
# TermUI.Runtime.run/1's `option()` type lists only the runtime's own keys, but
# the runtime hands the whole keyword to the root module's `init/1`, which is how
# Epix.Tui receives its `:epix` options. Dialyzer reads the extra key as a call
# that cannot succeed, so `Epix.Tui.run/1` looks like it never returns.
[
  {"lib/epix/chat/controller.ex", :callback_spec_type_mismatch},
  {"lib/epix/chat/controller.ex", :invalid_contract},
  {"lib/epix/tui.ex", :invalid_contract},
  {"lib/epix/tui.ex", :no_return}
]
