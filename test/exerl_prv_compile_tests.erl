-module(exerl_prv_compile_tests).

-include_lib("eunit/include/eunit.hrl").

-spec replaces_provider_test() -> ok.
replaces_provider_test() ->
    {ok, State0} = rebar_prv_compile:init(rebar_state:new()),
    Original = providers:get_provider(compile, rebar_state:providers(State0)),
    ?assertEqual(rebar_prv_compile, providers:module(Original)),
    {ok, State1} = exerl_prv_compile:init(State0),
    Provider = providers:get_provider(compile, rebar_state:providers(State1)),
    ?assertEqual(exerl_prv_compile, providers:module(Provider)),
    ?assertEqual(providers:opts(Original), providers:opts(Provider)),
    % Other plugins are still not allowed to replace providers
    ?assertNot(rebar_state:allow_provider_overrides(State1)),
    % A second plugin that brings in exerl does not add it once more
    {ok, State2} = exerl_prv_compile:init(State1),
    ?assertEqual(rebar_state:providers(State1), rebar_state:providers(State2)).

-spec not_built_outside_of_command_test() -> ok.
not_built_outside_of_command_test() ->
    {ok, AppInfo} = rebar_app_info:new(some_dep, "0.1.0", "some_dep"),
    ?assertNot(exerl_prv_compile:built(AppInfo)).
