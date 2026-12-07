// The ASP.NET Core server of tools/transcoding_bench_check.sh (decision 58): the library of
// LibraryServer.cs on Kestrel, with gRPC JSON transcoding, over HTTP/1.1 in cleartext.
//
//     TranscodingBench <port>
//
// It listens on 127.0.0.1:<port>, prints "listening on port <port>", and serves until it is
// killed.
using System.Net;
using Microsoft.AspNetCore.Server.Kestrel.Core;

var port = int.Parse(args[0]);
var builder = WebApplication.CreateBuilder();
builder.Logging.ClearProviders();
builder.WebHost.ConfigureKestrel(kestrel =>
    kestrel.Listen(IPAddress.Loopback, port, listen => listen.Protocols = HttpProtocols.Http1));
// Proto3 JSON as connect-zig writes it: no field at its default value (decision 38).
builder.Services.AddGrpc().AddJsonTranscoding(transcoding => transcoding.JsonSettings.IgnoreDefaultValues = true);
var app = builder.Build();
app.MapGrpcService<TranscodingBench.LibraryServer>();
await app.StartAsync();
Console.WriteLine($"listening on port {port}");
await app.WaitForShutdownAsync();
