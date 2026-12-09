-module(llm_wire_allocation_ffi).

%% One-shot adversarial loopback servers and a heap-bounded runner. They
%% exercise the pinned Gun/Cowlib response-header limits and the native JSON
%% decoder's allocation from the outside; nothing here parses HTTP for the
%% library.

-export([serve_h1/2, serve_h2/1, goaway_code/2, within_heap/2]).

%% Answers one HTTP/1.1 request with `Response`, written in one send, over
%% plaintext TCP or TLS with the loopback test certificate.
serve_h1(Tls, Response) ->
    {ok, Listen, Port} = listen(Tls),
    spawn(fun() ->
        case accept(Tls, Listen) of
            {ok, Socket} ->
                _ = read_head(Tls, Socket, <<>>),
                _ = send(Tls, Socket, Response),
                _ = drain(Tls, Socket),
                close(Tls, Socket);
            _ ->
                ok
        end,
        close(Tls, Listen)
    end),
    Port.

%% Speaks just enough HTTP/2 (prior knowledge, plaintext) to answer the first
%% request stream with `Frames`, then records the error code of the client's
%% GOAWAY. `goaway_code/2` reads that code from the returned server.
serve_h2(Frames) ->
    {ok, Listen, Port} = listen(false),
    Server = spawn(fun() ->
        Code =
            case gen_tcp:accept(Listen, 5000) of
                {ok, Socket} ->
                    ok = gen_tcp:send(Socket, frame(4, 0, 0, <<>>)),
                    Result =
                        case await_request(Socket, <<>>) of
                            {ok, Rest} ->
                                ok = gen_tcp:send(Socket, Frames),
                                await_goaway(Socket, Rest);
                            Error ->
                                Error
                        end,
                    gen_tcp:close(Socket),
                    Result;
                Error ->
                    Error
            end,
        gen_tcp:close(Listen),
        receive
            {get, From} -> From ! {goaway, self(), Code}
        after 10000 -> ok
        end
    end),
    {Port, Server}.

goaway_code(Server, Timeout) ->
    Server ! {get, self()},
    receive
        {goaway, Server, {ok, Code}} -> {ok, Code};
        {goaway, Server, _} -> {error, nil}
    after Timeout -> {error, nil}
    end.

%% Runs `Run` in a fresh process whose heap may not exceed `MaxWords`. Off-heap
%% binaries are not counted. True when `Run` returned within the bound.
within_heap(Run, MaxWords) ->
    Self = self(),
    {Pid, Ref} = spawn_opt(
        fun() ->
            _ = Run(),
            Self ! {within_heap_done, self()}
        end,
        [monitor, {max_heap_size, #{size => MaxWords, kill => true, error_logger => false}}]
    ),
    receive
        {within_heap_done, Pid} ->
            receive
                {'DOWN', Ref, process, Pid, _} -> true
            end;
        {'DOWN', Ref, process, Pid, _} ->
            false
    after 60000 ->
        exit(Pid, kill),
        false
    end.

listen(Tls) ->
    Base = [binary, {active, false}, {reuseaddr, true}, {ip, {127, 0, 0, 1}}],
    {ok, Listen} =
        case Tls of
            false ->
                gen_tcp:listen(0, Base);
            true ->
                {ok, _} = application:ensure_all_started(ssl),
                ssl:listen(
                    0,
                    Base ++
                        [
                            {certfile, "test/fixtures/loopback-test.crt"},
                            {keyfile, "test/fixtures/loopback-test.key"},
                            {alpn_preferred_protocols, [<<"http/1.1">>]}
                        ]
                )
        end,
    {ok, {_, Port}} =
        case Tls of
            false -> inet:sockname(Listen);
            true -> ssl:sockname(Listen)
        end,
    {ok, Listen, Port}.

accept(false, Listen) ->
    gen_tcp:accept(Listen, 5000);
accept(true, Listen) ->
    case ssl:transport_accept(Listen, 5000) of
        {ok, Socket} -> ssl:handshake(Socket, 5000);
        Error -> Error
    end.

recv(false, Socket) -> gen_tcp:recv(Socket, 0, 5000);
recv(true, Socket) -> ssl:recv(Socket, 0, 5000).
send(false, Socket, Data) -> gen_tcp:send(Socket, Data);
send(true, Socket, Data) -> ssl:send(Socket, Data).
close(false, Socket) -> gen_tcp:close(Socket);
close(true, Socket) -> ssl:close(Socket).

read_head(Tls, Socket, Buffer) ->
    case binary:match(Buffer, <<"\r\n\r\n">>) of
        nomatch ->
            case recv(Tls, Socket) of
                {ok, Data} -> read_head(Tls, Socket, <<Buffer/binary, Data/binary>>);
                Error -> Error
            end;
        _ ->
            ok
    end.

%% Waits until the client closes, so the response is not cut by our close.
drain(Tls, Socket) ->
    case recv(Tls, Socket) of
        {ok, _} -> drain(Tls, Socket);
        _ -> ok
    end.

frame(Type, Flags, Stream, Payload) ->
    <<(byte_size(Payload)):24, Type:8, Flags:8, 0:1, Stream:31, Payload/binary>>.

%% Skips the client preface, then reads frames until the first HEADERS.
await_request(Socket, Buffer) ->
    case Buffer of
        <<"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", Frames/binary>> ->
            await_frame(Socket, Frames, 1);
        _ when byte_size(Buffer) < 24 ->
            case gen_tcp:recv(Socket, 0, 5000) of
                {ok, Data} -> await_request(Socket, <<Buffer/binary, Data/binary>>);
                Error -> Error
            end;
        _ ->
            {error, preface}
    end.

await_goaway(Socket, Buffer) ->
    case await_frame(Socket, Buffer, 7) of
        {ok, {goaway, Code}} -> {ok, Code};
        Error -> Error
    end.

await_frame(Socket, Buffer, Wanted) ->
    case Buffer of
        <<Len:24, Type:8, _:8, _:32, Payload:Len/binary, Rest/binary>> ->
            case {Type, Payload} of
                {Wanted, <<_:32, Code:32, _/binary>>} when Wanted =:= 7 -> {ok, {goaway, Code}};
                {Wanted, _} when Wanted =/= 7 -> {ok, Rest};
                _ -> await_frame(Socket, Rest, Wanted)
            end;
        _ ->
            case gen_tcp:recv(Socket, 0, 5000) of
                {ok, Data} -> await_frame(Socket, <<Buffer/binary, Data/binary>>, Wanted);
                Error -> Error
            end
    end.
