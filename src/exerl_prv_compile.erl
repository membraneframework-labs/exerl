-module(exerl_prv_compile).

-moduledoc """
Stands in for rebar's `compile` provider to build dependencies in dependency order.

Rebar builds every dependency that has a project builder before all the others, in
`rebar_prv_compile:build_apps/3` (https://github.com/erlang/rebar3/issues/2419). A
Mix dependency is therefore built before the rebar dependencies it needs, which fails
as soon as its compilation calls into one of them or starts it as an application.

This provider builds the dependencies itself, in the order rebar sorted them in, and
then hands over to rebar's provider for everything else. A project builder gets no
access to the state, so the order cannot be fixed from within the builder.

Rebar's provider still goes through the same dependencies afterwards, as the list of
dependencies to build cannot be taken out of the state. That pass finds its own
dependencies up to date. `built/1` lets a project builder skip the ones built here.

Finally, the provider reads the application file each project builder generated. A
project builder cannot return what it built, so rebar keeps describing such an
application by what was known before the build. For a package from Hex that is the
version as a binary and no applications it depends on, which `rebar3 release` cannot
work with when it runs in the same command as the build.
""".

-export([
    init/1,
    do/1,
    format_error/1
]).

-export([built/1]).

-behaviour(provider).

-define(PROVIDER, compile).
-define(DEPS, [lock]).

% Label of the compiler DAGs of the builds done here. It differs from the one rebar's
% provider uses for dependencies, so rebar's check of its own DAGs, which may make it
% rebuild all dependencies, is not affected.
-define(TAG, exerl_apps).

% Key in the process dictionary for the names of the dependencies built here.
-define(BUILT, {?MODULE, built}).

-spec init(rebar_state:t()) -> {ok, rebar_state:t()}.
init(State) ->
    case providers:get_provider(?PROVIDER, rebar_state:providers(State)) of
        not_found ->
            {ok, State};
        Original ->
            case providers:module(Original) of
                ?MODULE ->
                    {ok, State};
                _ ->
                    {ok, override(Original, State)}
            end
    end.

-spec do(rebar_state:t()) -> {ok, rebar_state:t()} | {error, term()}.
do(State) ->
    Deps = rebar_state:deps_to_build(State),
    case lists:any(fun has_project_builder/1, Deps) of
        true ->
            State1 = build_deps(Deps, State),
            put(?BUILT, [rebar_app_info:name(AppInfo) || AppInfo <- Deps]),
            try
                read_app_files(rebar_prv_compile:do(State1))
            after
                erase(?BUILT)
            end;
        false ->
            % Rebar orders the dependencies it builds itself by analysing their sources.
            read_app_files(rebar_prv_compile:do(State))
    end.

-doc "Whether this provider built the dependency during the command that is running.".
-spec built(rebar_app_info:t()) -> boolean().
built(AppInfo) ->
    case get(?BUILT) of
        undefined -> false;
        Names -> lists:member(rebar_app_info:name(AppInfo), Names)
    end.

-spec format_error(any()) -> iolist().
format_error(Reason) ->
    rebar_prv_compile:format_error(Reason).

% Rebar only lets project plugins replace a provider. Exerl is also used as a plugin
% of a dependency, and the order of the build has to be right there as well.
override(Original, State) ->
    Provider = providers:create([
        {name, ?PROVIDER},
        {module, ?MODULE},
        {bare, true},
        {deps, ?DEPS},
        {example, "rebar3 compile"},
        {short_desc, "Compile apps .app.src and .erl files."},
        {desc, providers:desc(Original)},
        {opts, providers:opts(Original)},
        {profiles, providers:profiles(Original)}
    ]),
    Allowed = rebar_state:allow_provider_overrides(State),
    State1 = rebar_state:add_provider(rebar_state:allow_provider_overrides(State, true), Provider),
    rebar_state:allow_provider_overrides(State1, Allowed).

% The dependencies arrive sorted so that each one comes after those it depends on.
% Rebar keeps that order within a call for the dependencies of one kind, so each run
% of dependencies of the same kind is built with one call.
build_deps(Deps, State) ->
    rebar_paths:set_paths([deps], State),
    Providers = rebar_state:providers(State),
    Compiled = lists:flatmap(
        fun(Run) ->
            lists:foreach(
                fun(AppInfo) ->
                    rebar_prv_compile:copy_app_dirs(
                        AppInfo, rebar_app_info:dir(AppInfo), rebar_app_info:out_dir(AppInfo)
                    )
                end,
                Run
            ),
            rebar_prv_compile:compile(State, Providers, Run, ?TAG)
        end,
        runs(Deps)
    ),
    rebar_state:merge_all_deps(State, Compiled).

runs([]) ->
    [];
runs([AppInfo | _] = Deps) ->
    Kind = has_project_builder(AppInfo),
    {Run, Rest} = lists:splitwith(fun(Dep) -> has_project_builder(Dep) =:= Kind end, Deps),
    [Run | runs(Rest)].

read_app_files({ok, State}) ->
    Deps = [read_app_file(AppInfo) || AppInfo <- rebar_state:all_deps(State)],
    Apps = [read_app_file(AppInfo) || AppInfo <- rebar_state:project_apps(State)],
    {ok, rebar_state:project_apps(rebar_state:all_deps(State, Deps), Apps)};
read_app_files(Error) ->
    Error.

read_app_file(AppInfo) ->
    case has_project_builder(AppInfo) andalso rebar_app_info:app_file(AppInfo) of
        false ->
            AppInfo;
        undefined ->
            AppInfo;
        AppFile ->
            update_from_details(AppInfo, AppFile, rebar_config:consult_app_file(AppFile))
    end.

% The same fields rebar fills in when it discovers an application that is built already.
update_from_details(AppInfo, AppFile, [{application, _Name, Details}]) ->
    Vsn = proplists:get_value(vsn, Details),
    Setters = [
        {fun rebar_app_info:app_file/2, AppFile},
        {fun rebar_app_info:app_details/2, Details},
        {fun rebar_app_info:vsn/2, Vsn},
        {fun rebar_app_info:original_vsn/2, Vsn},
        {fun rebar_app_info:applications/2, proplists:get_value(applications, Details, [])},
        {
            fun rebar_app_info:included_applications/2,
            proplists:get_value(included_applications, Details, [])
        },
        {
            fun rebar_app_info:optional_applications/2,
            proplists:get_value(optional_applications, Details, [])
        }
    ],
    lists:foldl(fun({Set, Value}, Acc) -> Set(Acc, Value) end, AppInfo, Setters);
update_from_details(AppInfo, _AppFile, _Other) ->
    AppInfo.

has_project_builder(AppInfo) ->
    Type = rebar_app_info:project_type(AppInfo),
    Type =/= rebar3 andalso Type =/= undefined.
