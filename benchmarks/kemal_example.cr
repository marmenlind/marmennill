# Compiler and context entry point in a temporary copy only.
require "./src/kemal"

before_all { |env| env.response.headers["X-App"] = "example" }
get "/hello/:name" { |env| env.params.url["name"] }
post "/messages" { |env| env.params.json["message"].to_s }
post "/upload" { |env| env.params.body["name"] + env.params.files.size.to_s }
get "/file" { |env| send_file(env, env.params.query["path"]) }
logging(false)
serve_static(false)
Kemal::CLI.new(ARGV)
Kemal.config.setup
request = HTTP::Request.new("GET", "/hello/user")
context = HTTP::Server::Context.new(request, HTTP::Server::Response.new(IO::Memory.new))
Kemal::RouteHandler::INSTANCE.call(context)
