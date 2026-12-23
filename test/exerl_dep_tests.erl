-module(exerl_dep_tests).

-include_lib("eunit/include/eunit.hrl").

-spec resolution_test_() -> term().
resolution_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(Dir) ->
        [
            % The newest patch release, not the prerelease of the next minor version
            ?_assertEqual(~"v1.19.6", locked_tag("1.19.5", Dir)),
            % The newest release, neither a prerelease nor the build of a branch
            ?_assertEqual(~"v1.20.2", locked_tag("1.19", Dir)),
            ?_assertEqual(~"v1.21.0-rc.0", locked_tag("1.21.0-rc.0", Dir)),
            % Releases that have no build for the running OTP release are skipped
            ?_assertEqual(~"v1.18.4", locked_tag("1.18.0", Dir)),
            % Finding nothing refreshes the list from the network, so this one goes last
            ?_assertError({no_matching_builds, "0.0.1"}, locked_tag("0.0.1", Dir))
        ]
    end}.

-spec build_for_otp_test_() -> term().
build_for_otp_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(Dir) ->
        Otp = list_to_binary(erlang:system_info(otp_release)),
        [
            % The build for the running OTP release wins over the ones for older releases
            ?_assertEqual(<<"v1.19.6-otp-", Otp/binary>>, build_name(~"v1.19.6", Dir)),
            % Without one, the newest build for an older release is used
            ?_assertEqual(~"v1.17.3-otp-2", build_name(~"v1.17.3", Dir)),
            % Finding nothing refreshes the list from the network, so this one goes last
            ?_assertError({no_build_for_otp, ~"v0.0.1", _}, build_name(~"v0.0.1", Dir))
        ]
    end}.

setup() ->
    Dir = filename:absname(
        filename:join("_build", "dep_test_" ++ integer_to_list(erlang:unique_integer([positive])))
    ),
    Otp = list_to_integer(erlang:system_info(otp_release)),
    Rows = [
        row(Name, OtpVersion)
     || {Name, OtpVersions} <- [
            {"main", [Otp]},
            {"v1.17.3", [1, 2]},
            {"v1.18.4", [Otp]},
            {"v0.0.1", [Otp + 1]},
            {"v1.18.5", [Otp + 1]},
            {"v1.19.5", [Otp - 1, Otp]},
            {"v1.19.6", [Otp - 1, Otp]},
            {"v1.20.0-rc.6", [Otp]},
            {"v1.20.2", [Otp]},
            {"v1.21", [Otp]},
            {"v1.21.0-rc.0", [Otp]}
        ],
        OtpVersion <- OtpVersions
    ],
    File = filename:join([Dir, "exerl", "builds.txt"]),
    ok = filelib:ensure_dir(File),
    ok = file:write_file(File, Rows),
    Dir.

cleanup(Dir) ->
    ok = file:del_dir_r(Dir).

row(Name, OtpVersion) ->
    io_lib:format("~s-otp-~b 0123456789abcdef 2026-01-01T00:00:00Z 0123456789abcdef~n", [
        Name, OtpVersion
    ]).

builds(Dir) ->
    State = rebar_state:set(rebar_state:new(), global_rebar_dir, Dir),
    exerl_dep_builds:new(State).

locked_tag(Requirement, Dir) ->
    {ok, AppInfo0} = rebar_app_info:new(elixir, "0.0.0", Dir),
    AppInfo = rebar_app_info:source(AppInfo0, {ex, Requirement}),
    {ex, ~"elixir", tag, Tag} = exerl_dep:lock(AppInfo, builds(Dir)),
    Tag.

build_name(Tag, Dir) ->
    exerl_dep_build:name(exerl_dep:build_for_tag(Tag, builds(Dir))).
