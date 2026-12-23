-module(exerl_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([
    compiled_sources/1,
    dependency_order/1,
    fresh_mix_home/1,
    release_from_clean/1,
    mix_dependencies/1,
    consolidated_protocols/1,
    stale_dependency_protocol/1,
    release/1
]).

-type config() :: [{atom(), term()}].

-doc "Exercise the bundled consumer project using the local plugin in a separate VM.".
-spec suite() -> [tuple()].
suite() ->
    [{timetrap, {minutes, 15}}].

-spec all() -> [atom()].
all() ->
    [
        compiled_sources,
        dependency_order,
        fresh_mix_home,
        release_from_clean,
        mix_dependencies,
        consolidated_protocols,
        stale_dependency_protocol,
        release
    ].

-spec init_per_suite(config()) -> config().
init_per_suite(Config) ->
    Project = prepare_project("exerl_test", Config),
    Rebar = os:find_executable("rebar3"),
    Output = run_output(Rebar, ["compile"], Project, []),
    [{project, Project}, {rebar, Rebar}, {compile_output, Output} | Config].

-spec end_per_suite(config()) -> ok.
end_per_suite(_Config) ->
    ok.

-doc "Compile all top-level and nested Elixir modules alongside Erlang sources.".
-spec compiled_sources(config()) -> ok.
compiled_sources(Config) ->
    eval(Config, "compiled_sources").

-doc "Build a dependency after the ones it depends on, whichever tool builds them.".
-spec dependency_order(config()) -> ok.
dependency_order(Config) ->
    Output = ?config(compile_output, Config),
    Position = fun(App) ->
        {match, [{Start, _}]} = re:run(Output, "Compiling " ++ App ++ "\\b"),
        Start
    end,
    % Mix dependencies that depend on telemetry, which Rebar builds
    lists:foreach(
        fun(App) -> ?assert(Position("telemetry") < Position(App)) end,
        ["thousand_island", "plug", "bandit", "phoenix"]
    ),
    % Mix dependencies among each other
    ?assert(Position("thousand_island") < Position("bandit")),
    ?assert(Position("plug") < Position("phoenix")).

-doc """
Hex is installed while the first Mix dependency is built, on a machine that never ran
Mix, and stays usable for the next ones.
""".
-spec fresh_mix_home(config()) -> ok.
fresh_mix_home(Config) ->
    % plug_crypto has no dependencies, so Mix does not ask Hex about any while it is
    % built first. plug has some, so its build needs modules of Hex not loaded so far.
    Project = prepare_project("fresh_mix_home", Config),
    Home = fun(Name) ->
        filename:join([?config(priv_dir, Config), "fresh_mix_home_homes", Name])
    end,
    run(
        ?config(rebar, Config),
        ["compile"],
        Project,
        [{"MIX_HOME", Home("mix")}, {"HEX_HOME", Home("hex")}]
    ),
    ?assertMatch([_], filelib:wildcard(filename:join([Home("mix"), "archives", "hex-*"]))),
    Lib = filename:join([Project, "_build", "default", "lib"]),
    ?assert(filelib:is_regular(filename:join([Lib, "plug", "ebin", "plug.app"]))).

-doc """
A release is assembled by the command that builds the Mix dependencies, with their
versions and the applications they depend on.
""".
-spec release_from_clean(config()) -> ok.
release_from_clean(Config) ->
    Project = prepare_project("fresh_mix_home", "release_from_clean", Config),
    run(?config(rebar, Config), ["release"], Project),
    Release = filename:join([Project, "_build", "default", "rel", "fresh_mix_home"]),
    {ok, [{release, _, _, Apps}]} = file:consult(
        filename:join([Release, "releases", "0.0.1", "fresh_mix_home.rel"])
    ),
    ?assertEqual({plug, "1.19.2"}, lists:keyfind(plug, 1, Apps)),
    % Applications only plug depends on
    lists:foreach(
        fun(App) -> ?assert(lists:keymember(App, 1, Apps)) end,
        [plug_crypto, mime, telemetry, elixir]
    ).

-doc "Build both Rebar and Mix dependencies and generate loadable OTP applications.".
-spec mix_dependencies(config()) -> ok.
mix_dependencies(Config) ->
    eval(Config, "mix_dependencies").

-doc "The post-compile hook emits consolidated protocols into the consumer application.".
-spec consolidated_protocols(config()) -> ok.
consolidated_protocols(Config) ->
    eval(Config, "consolidated_protocols"),
    Ebin = filename:join([lib_dir(Config), "exerl_test", "ebin"]),
    % Protocols of dependencies are consolidated like the builtin ones
    ?assert(filelib:is_regular(filename:join(Ebin, "Elixir.Plug.Exception.beam"))),
    % Hex is on the code path of rebar once a Mix dependency was built. It is not part
    % of the project, and Mix may have installed a build of it made by another Elixir.
    ?assertEqual([], filelib:wildcard(filename:join(Ebin, "Elixir.Hex.*.beam"))).

-doc "Remove consolidated copies when a dependency changes a protocol into a regular module.".
-spec stale_dependency_protocol(config()) -> ok.
stale_dependency_protocol(Config) ->
    Ebin = filename:join([lib_dir(Config), "exerl_test", "ebin"]),
    Temp = filename:join(?config(priv_dir, Config), "old_protocol"),
    ok = filelib:ensure_dir(filename:join(Temp, "placeholder")),
    eval(Config, "stale_dependency_protocol"),
    run(?config(rebar, Config), ["consolidate_protocols"], ?config(project, Config)),
    ?assertNot(filelib:is_regular(filename:join(Ebin, "Elixir.Easter.beam"))),
    eval(Config, "regular_dependency").

-doc "Assemble a release retaining consolidated protocols but excluding their originals.".
-spec release(config()) -> ok.
release(Config) ->
    Project = ?config(project, Config),
    run(?config(rebar, Config), ["release"], Project),
    Release = filename:join([Project, "_build", "default", "rel", "exerl_test"]),
    ?assert(filelib:is_regular(filename:join([Release, "bin", "exerl_test"]))),
    {ok, [{release, _, _, Apps}]} = file:consult(
        filename:join([Release, "releases", "0.0.1", "exerl_test.rel"])
    ),
    lists:foreach(
        fun(App) -> ?assert(lists:keymember(App, 1, Apps)) end,
        [exerl_test, tzdata, easter, elixir]
    ),
    ReleaseLib = filename:join(Release, "lib"),
    lists:foreach(
        fun(Protocol) ->
            Beam = atom_to_list(Protocol) ++ ".beam",
            ?assertMatch(
                [_],
                filelib:wildcard(
                    filename:join([ReleaseLib, "exerl_test-*", "ebin", Beam])
                )
            )
        end,
        protocols(Config)
    ),
    BinDir = filename:join([code:root_dir(), "erts-" ++ erlang:system_info(version), "bin"]),
    run(
        filename:join(BinDir, "erlexec"),
        [
            "-noshell",
            "-mode",
            "embedded",
            "-boot",
            filename:join([Release, "releases", "0.0.1", "start"]),
            "-tzdata",
            "autoupdate",
            "disabled"
        ] ++ check_args(Config, "release"),
        Project,
        [{"ROOTDIR", Release}, {"BINDIR", BinDir}, {"EMU", "beam"}, {"PROGNAME", "erl"}]
    ).

% Copy a consumer project from the data directory and make it use this checkout of exerl.
prepare_project(Name, Config) ->
    prepare_project(Name, Name, Config).

prepare_project(FixtureName, Name, Config) ->
    Source = proplists:get_value(source, ?MODULE:module_info(compile)),
    Root = filename:dirname(filename:dirname(Source)),
    Project = filename:join(?config(priv_dir, Config), Name),
    Fixture = filename:join(?config(data_dir, Config), FixtureName),
    filelib:fold_files(
        Fixture,
        ".*",
        true,
        fun(Path, ok) ->
            Relative = lists:nthtail(length(filename:split(Fixture)), filename:split(Path)),
            Target = filename:join([Project | Relative]),
            ok = filelib:ensure_dir(Target),
            {ok, _} = file:copy(Path, Target),
            ok
        end,
        ok
    ),
    Checkout = filename:join([Project, "_checkouts", "exerl"]),
    ok = filelib:ensure_dir(Checkout),
    ok = file:make_symlink(Root, Checkout),
    {ok, _} = file:copy(
        filename:join(Root, "rebar.config.script"),
        filename:join(Project, "rebar.config.script")
    ),
    select_elixir(Project),
    Project.

lib_dir(Config) ->
    filename:join([?config(project, Config), "_build", "default", "lib"]).

select_elixir(Project) ->
    LockFile = filename:join(Project, "rebar.lock"),
    case os:getenv("EXERL_TEST_ELIXIR") =/= false andalso filelib:is_regular(LockFile) of
        false ->
            ok;
        true ->
            {ok, [{Format, Locks} | Metadata]} = file:consult(LockFile),
            Selected = [
                Lock
             || Lock = {_, Source, _} <- Locks,
                element(1, Source) =/= ex
            ],
            ok = file:write_file(
                LockFile,
                [io_lib:format("~p.~n", [Term]) || Term <- [{Format, Selected} | Metadata]]
            )
    end.

protocols(Config) ->
    [
        'Elixir.String.Chars',
        'Elixir.List.Chars',
        'Elixir.Inspect',
        'Elixir.Enumerable',
        'Elixir.Collectable'
    ] ++
        case
            filelib:is_regular(
                filename:join([lib_dir(Config), "elixir", "ebin", "Elixir.JSON.Encoder.beam"])
            )
        of
            true -> ['Elixir.JSON.Encoder'];
            false -> []
        end.

check_args(Config, Test) ->
    DataDir = ?config(data_dir, Config),
    {ok, Code} = file:read_file(filename:join(DataDir, "checks.erl")),
    [
        "-eval",
        binary_to_list(Code),
        "-extra",
        Test,
        filename:join([lib_dir(Config), "exerl_test", "ebin"]),
        filename:join(?config(priv_dir, Config), "old_protocol"),
        DataDir
        | [atom_to_list(Protocol) || Protocol <- protocols(Config)]
    ].

eval(Config, Test) ->
    Paths = filelib:wildcard(filename:join([lib_dir(Config), "*", "ebin"])),
    run(
        os:find_executable("erl"),
        ["-noshell", "-pa" | Paths] ++ check_args(Config, Test),
        ?config(project, Config)
    ).

run(Executable, Args, Dir) ->
    run(Executable, Args, Dir, []).

run(Executable, Args, Dir, Env) ->
    _ = run_output(Executable, Args, Dir, Env),
    ok.

run_output(Executable, Args, Dir, Env) ->
    ct:pal("Running ~ts ~p in ~ts", [Executable, Args, Dir]),
    Port = open_port(
        {spawn_executable, Executable},
        [
            binary,
            exit_status,
            stderr_to_stdout,
            use_stdio,
            {args, Args},
            {cd, Dir},
            {env, [{"REBAR_BASE_DIR", false} | Env]}
        ]
    ),
    try
        collect_output(Port, [])
    after
        case erlang:port_info(Port) of
            undefined -> ok;
            _ -> port_close(Port)
        end
    end.

collect_output(Port, Acc) ->
    receive
        {Port, {data, Data}} ->
            collect_output(Port, [Data | Acc]);
        {Port, {exit_status, Status}} ->
            Output = iolist_to_binary(lists:reverse(Acc)),
            ct:pal("~ts", [Output]),
            case Status of
                0 -> Output;
                _ -> ct:fail({command_failed, Status})
            end
    end.
