-module(nexpanel_sup).
-behaviour(supervisor).
-export([start_link/0, init/1]).

start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    np_cache:init(),
    _ = ets:info(np_dl) =:= undefined andalso ets:new(np_dl, [named_table, public, set, {write_concurrency, true}]),
    Db = [#{id => {np_db, I}, start => {np_db, start_link, [I]}} || I <- lists:seq(1, np_db:size())],
    Children = Db ++ [
        #{id => np_kv, start => {np_kv, start_link, []}},
        #{id => np_stats, start => {np_stats, start_link, []}},
        #{id => np_epg, start => {np_epg, start_link, []}},
        #{id => np_watch, start => {np_watch, start_link, []}},
        #{id => np_audio, start => {np_audio, start_link, []}},
        #{id => np_backup, start => {np_backup, start_link, []}},
        #{id => np_dbbackup, start => {np_dbbackup, start_link, []}},
        #{id => np_pg, start => {pg, start_link, [np_links]}},
        #{id => np_sync, start => {np_sync, start_link, []}},
        #{id => np_lbwatch, start => {np_lbwatch, start_link, []}},
        #{id => np_certwatch, start => {np_certwatch, start_link, []}},
        #{id => np_resale, start => {np_resale, start_link, []}},
        #{id => np_alerts, start => {np_alerts, start_link, []}},
        #{id => np_remind, start => {np_remind, start_link, []}},
        #{id => np_autorestart, start => {np_autorestart, start_link, []}},
        #{id => np_update, start => {np_update, start_link, []}},
        #{id => np_modules, start => {np_modules, start_link, []}, shutdown => 10000},
        #{id => np_boot, start => {np_boot, start_link, []}, restart => transient}
    ],
    {ok, {#{strategy => one_for_one, intensity => 100, period => 10}, Children}}.
