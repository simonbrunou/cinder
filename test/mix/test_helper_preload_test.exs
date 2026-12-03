defmodule Cinder.TestHelperPreloadTest do
  # The preload `test/test_helper.exs` runs before `ExUnit.start/1` (#1730). Without it, a module
  # no earlier call loaded loads on its first call, through the VM's one code server, and on a
  # loaded host such a load stalled a timed call in `Cinder.Accounts.OIDC.HTTPAdapterTest` past
  # 15 s.
  use ExUnit.Case, async: true

  test "every module of the :cinder application is loaded when the test runs" do
    modules = Application.spec(:cinder, :modules)

    # Positive control: the list holds the modules of the timed call that stalled.
    assert Cinder.Accounts.OIDC.HTTPAdapter in modules
    assert Cinder.HTTPPolicy in modules

    assert Enum.reject(modules, &:erlang.module_loaded/1) == []
  end

  test "every module of :req, :plug and :jason is loaded when the test runs" do
    # The sightings stalled loading a module under `Req.Steps.run_plug/1` and `Req.merge/2`. In a
    # one-file probe run without the preload, the stubbed adapter call loaded modules of these
    # three applications.
    for app <- [:req, :plug, :jason],
        module <- Application.spec(app, :modules) do
      assert {module, :erlang.module_loaded(module)} == {module, true}
    end
  end
end
