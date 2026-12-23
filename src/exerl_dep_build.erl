-module(exerl_dep_build).

-export([
    parse/1,
    name/1,
    version/1,
    tag/1,
    otp_version/1,
    url/1,
    sha256sum/1,
    is_release/1,
    is_prerelease/1
]).

-export_type([t/0]).

-record(build, {
    name :: binary(),
    version :: rebar_semver:version() | undefined,
    version_raw :: binary() | undefined,
    otp_version :: non_neg_integer() | undefined,
    commit :: binary(),
    sha256sum :: binary() | undefined,
    timestamp :: binary()
}).
-opaque t() :: #build{}.

name(#build{name = N}) -> N.
version(#build{version = V}) -> V.
tag(#build{version_raw = N}) -> N.
otp_version(#build{otp_version = V}) -> V.
sha256sum(#build{sha256sum = S}) -> S.

-doc "Whether the build is of a tagged version, as opposed to a branch like `v1.19`.".
-spec is_release(t()) -> boolean().
is_release(#build{version = {{_, _, _}, _}}) -> true;
is_release(#build{}) -> false.

-spec is_prerelease(t()) -> boolean().
is_prerelease(#build{version = {_, {Pre, _}}}) -> Pre =/= [].

url(B) ->
    list_to_binary(["https://builds.hex.pm/builds/elixir/", B#build.name, ".zip"]).

parse(Row) ->
    case string:split(Row, " ", all) of
        [RefOtp, Commit, Timestamp, Sha256Sum | _] ->
            make_record(RefOtp, Commit, Timestamp, Sha256Sum);
        [RefOtp, Commit, Timestamp] ->
            make_record(RefOtp, Commit, Timestamp, undefined);
        [<<>>] ->
            % Skipping empty row
            false;
        Else ->
            rebar_api:error("[exerl] Failed to parse build row: ~p", [Else]),
            false
    end.

make_record(RefOtp, Commit, Timestamp, Sha256Sum) ->
    expand_record(#build{
        name = RefOtp,
        commit = Commit,
        timestamp = Timestamp,
        sha256sum = Sha256Sum
    }).

expand_record(Build = #build{name = RefOtp}) ->
    case string:split(RefOtp, "-otp-") of
        [Ref, Otp] ->
            VersionRaw = unicode:characters_to_binary(string:trim(Ref, leading, "v")),
            case rebar_semver:parse_version(VersionRaw) of
                {ok, Version} ->
                    {true, Build#build{
                        version = Version,
                        version_raw = Ref,
                        otp_version = binary_to_integer(Otp)
                    }};
                Err ->
                    rebar_api:debug("[exerl] Failed to parse version ~s: ~p", [Ref, Err]),
                    false
            end;
        _ ->
            false
    end.
