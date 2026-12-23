-module(exerl_dep).

-export([
    init/1
]).

-export([
    init/2,
    lock/2,
    download/4,
    needs_update/2,
    make_vsn/2
]).

-export([build_for_tag/2]).

% Lock format: version as a string

-behaviour(rebar_resource_v2).
-define(RES, ex).
-define(FULL, elixir_full).

-spec init(rebar_state:t()) -> {ok, rebar_state:t()}.
init(State) ->
    State1 = rebar_state:add_resource(State, {?RES, ?MODULE}),
    {ok, State1}.

-spec init(atom(), rebar_state:t()) -> {ok, rebar_resource_v2:resource()}.
init(Type, State) ->
    Builds = exerl_dep_builds:new(State),
    Resource = rebar_resource_v2:new(Type, ?MODULE, Builds),
    {ok, Resource}.

lock(AppInfo, Builds) ->
    case rebar_app_info:source(AppInfo) of
        {?RES, Version} ->
            Name = rebar_app_info:name(AppInfo),
            {tag, Version1} = find_matching(Version, Builds),
            {?RES, Name, tag, Version1};
        % {?RES, Name, Version} ->
        %     {tag, Version1} = find_matching(Version),
        %     {?RES, Name, tag, Version1};
        {?RES, _, tag, _} = Lock ->
            Lock
    end.

needs_update(AppInfo, _Releases) ->
    {?RES, _Name, tag, Vsn} = rebar_app_info:source(AppInfo),
    rebar_api:debug("OldVsn: ~p, Vsn: ~p", [rebar_app_info:original_vsn(AppInfo), Vsn]),
    % TODO
    false.

download(TmpDir, AppInfo, State, Builds) ->
    try
        do_download(TmpDir, AppInfo, State, Builds)
    catch
        Cat:Reason:St ->
            E = erl_error:format_exception(Cat, Reason, St),
            rebar_api:error("Error: ~s", [E]),
            E
    end.

do_download(TmpDir, AppInfo, State, Builds) ->
    {?RES, Name, tag, Tag} = lock(AppInfo, Builds),
    rebar_api:debug("Ensuring that tag ~s is cached", [Tag]),

    Build = build_for_tag(Tag, Builds),

    Path = ensure_pkg(State, Build),
    rebar_api:debug("Downloaded precompiled Elixir to ~s", [Path]),

    % elp:ignore W0023 (atoms_exhaustion)
    NameAtom = binary_to_atom(Name),
    RebarConfig = filename:join(TmpDir, "rebar.config"),

    case NameAtom of
        ?FULL ->
            % Write fake app file for the meta package
            AppFile = filename:join([
                TmpDir,
                "ebin",
                atom_to_list(?FULL) ++ ".app"
            ]),
            filelib:ensure_dir(AppFile),

            AppData =
                {application, ?FULL, [
                    {description, "Meta-package for Elixir"},
                    {vsn, binary_to_list(Tag)},
                    {modules, []},
                    {registered, []},
                    {applications, [kernel, stdlib]}
                ]},

            ok = file:write_file(
                AppFile,
                io_lib:format("~p.~n", [AppData])
            );
        _ ->
            extract_lib_from_pkg(Path, Name, TmpDir)
    end,

    Deps = [{N, {?RES, atom_to_binary(N), tag, Tag}} || N <- deps(NameAtom)],
    file:write_file(RebarConfig, io_lib:format("~p.", [{deps, Deps}])),

    ok.

make_vsn(_Param, _State) ->
    {error, "Replacing version of type elixir is not supported"}.

extract_lib_from_pkg(Filename, App, Dest) ->
    Prefix = lists:flatten(["lib/", binary_to_list(App), "/"]),
    PrefixLen = length(Prefix),

    {ok, _} = zip:foldl(
        fun(Name0, _GetInfo, GetBin, Acc) ->
            Name = ensure_string(Name0),
            case lists:prefix(Prefix, Name) andalso lists:last(Name) =/= $/ of
                true ->
                    rebar_api:debug("Found file ~s in zip", [Name]),

                    % Unpack
                    NameWithoutPrefix = lists:nthtail(PrefixLen, Name),
                    Dest1 = filename:join(Dest, NameWithoutPrefix),
                    filelib:ensure_dir(Dest1),
                    file:write_file(Dest1, GetBin()),
                    Acc;
                false ->
                    Acc
            end
        end,
        ok,
        binary_to_list(Filename)
    ),

    ok.

find_matching({tag, Tag}, _Builds) ->
    {tag, list_to_binary([Tag])};
find_matching(Requirement, Builds) ->
    {ok, Req} = rebar_semver:parse_constraint(list_to_binary("~> " ++ Requirement)),
    rebar_api:debug("Trying to find release from requirement ~s", [Requirement]),
    % A prerelease is only wanted when the requirement names one. The upper bound of
    % `~>` does not rule them out: 1.20.0-rc.1 sorts below 1.20.0, so it matches "1.19.5".
    AllowPre = lists:member($-, Requirement),
    Matching = select(
        fun(Build) ->
            exerl_dep_build:is_release(Build) andalso
                (AllowPre orelse not exerl_dep_build:is_prerelease(Build)) andalso
                rebar_semver:match(exerl_dep_build:version(Build), Req)
        end,
        Builds
    ),

    case Matching of
        [] ->
            error({no_matching_builds, Requirement});
        _ ->
            ok
    end,

    [BestMatch | _] = lists:sort(
        fun(Lhs, Rhs) ->
            rebar_semver:cmp(exerl_dep_build:version(Lhs), exerl_dep_build:version(Rhs)) =/= lt
        end,
        Matching
    ),

    {tag, exerl_dep_build:tag(BestMatch)}.

-doc """
The build of a tag for the running OTP release, or for the newest older one that
Elixir was built for.
""".
-spec build_for_tag(binary(), exerl_dep_builds:t()) -> exerl_dep_build:t().
build_for_tag(Tag, Builds) ->
    case select(fun(Build) -> exerl_dep_build:tag(Build) =:= Tag end, Builds) of
        [] ->
            error({no_build_for_otp, Tag, erlang:system_info(otp_release)});
        Matching ->
            [Newest | _] = lists:sort(
                fun(Lhs, Rhs) ->
                    exerl_dep_build:otp_version(Lhs) >= exerl_dep_build:otp_version(Rhs)
                end,
                Matching
            ),
            Newest
    end.

% The builds that the running OTP release can load and that pass the filter. The
% cached list is refreshed once before giving up, as it may be older than the build.
select(Filter, Builds) ->
    OtpVersion = list_to_integer(erlang:system_info(otp_release)),
    Select = fun(All) ->
        [
            Build
         || Build <- All,
            exerl_dep_build:otp_version(Build) =< OtpVersion,
            Filter(Build)
        ]
    end,
    case Select(exerl_dep_builds:builds(Builds)) of
        [] ->
            Select(exerl_dep_builds:builds(exerl_dep_builds:update(Builds)));
        Selected ->
            Selected
    end.

-spec ensure_pkg(rebar_state:t(), exerl_dep_build:t()) -> file:filename_all().
ensure_pkg(State, Build) ->
    CacheDir = cache_dir(State),

    Dest = list_to_binary(["elixir-", exerl_dep_build:name(Build), ".ez"]),
    DestPath = filename:join(CacheDir, Dest),

    case filelib:is_regular(DestPath) of
        true ->
            rebar_api:debug("File ~s exists", [DestPath]),
            ok;
        false ->
            filelib:ensure_dir(DestPath),
            DataUrl = exerl_dep_build:url(Build),

            rebar_api:debug("File ~s does not exist, downloading ~s", [DestPath, DataUrl]),
            exerl_dep_web:download_to_file(DataUrl, DestPath),

            Hash0 = binary:decode_hex(
                binary:part(
                    exerl_dep_build:sha256sum(Build), {0, 64}
                )
            ),

            % Verify checksum:
            {ok, Data} = file:read_file(DestPath),
            Hash1 = crypto:hash(sha256, Data),

            case Hash1 of
                Hash0 ->
                    % Checksum verified, all good
                    ok;
                _ ->
                    file:delete(DestPath),
                    file:delete(list_to_binary([DestPath, ".sha256sum"])),
                    error(checksum_failed)
            end
    end,
    DestPath.

-spec cache_dir(rebar_state:t()) -> file:filename_all().
cache_dir(State) ->
    Dir = rebar_dir:global_cache_dir(rebar_state:opts(State)),
    filename:join([
        Dir,
        "exerl",
        list_to_binary(["otp", erlang:system_info(otp_release)])
    ]).

deps(elixir) -> [];
deps(eex) -> [elixir];
deps(logger) -> [elixir];
deps(mix) -> [elixir, eex, logger];
deps(ex_unit) -> [mix];
deps(iex) -> [iex];
deps(elixir_full) -> [elixir, eex, iex, logger, mix, ex_unit].

ensure_string(V) when is_binary(V) ->
    binary_to_list(V);
ensure_string(V) when is_list(V) ->
    V.
