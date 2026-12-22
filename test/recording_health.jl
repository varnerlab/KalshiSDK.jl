# A stream whose buffered data fails to reach disk during a heartbeat -
struct FailingFlush <: IO end
Base.flush(::FailingFlush) = error("simulated flush failure");
Base.close(::FailingFlush) = nothing;

@testset "The watchdog reports data loss only for the latest run" begin

    # Run the actual watchdog so the check includes the process exit code -
    directory = mktempdir();
    watchdog = joinpath(@__DIR__, "..", "scripts", "watchdog.jl");
    project = dirname(Base.active_project());
    command = addenv(`$(Base.julia_cmd()) --project=$(project) $(watchdog) $(directory)`, "NOTIFY" => "0");

    # Each run appends to the same log and replaces the heartbeat -
    for mode ∈ (:write, :clean, :flush, :clean)
        recorder = connect_recorder(CLIENT; market_tickers = ["M1"], output_dir = directory);
        recorder.events_io = open(recorder.events_path, "a");
        KalshiSDK._log_event!(recorder, "info", "started", Dict());
        KalshiSDK._open_hour!(recorder, KalshiSDK._hour_stamp(now(UTC)));

        # Inject a write or flush error without affecting the event log -
        if mode != :clean
            close(recorder.data_io);
            recorder.data_io = mode == :write ? IOBuffer("read only") : FailingFlush();
        end

        # Stop through the normal path even after data loss -
        if mode != :flush
            KalshiSDK._record_message!(recorder, Dict("type" => "trade"));
        end
        quietly(() -> KalshiSDK.stop!(recorder));
        @test last(logged_events(directory))["event"] == "stopped"
        beat = JSON.parsefile(recorder.heartbeat_path);
        @test beat["counters"]["write_errors"] == (mode == :clean ? 0 : 1)

        # A subsequent clean run must pass despite failures in the same event log -
        output = IOBuffer();
        process = run(pipeline(ignorestatus(command); stdout = output));
        report = String(take!(output));
        if mode == :clean
            @test process.exitcode == 0
            @test !occursin("UNHEALTHY", report)
        else
            @test process.exitcode == 1
            @test occursin("UNHEALTHY", report) && occursin("incomplete", report)
        end
    end
end
