pub mod app_config;
pub mod args;
pub mod client;
pub mod commands;
pub mod config;
pub mod format;
pub mod help;
mod oauth;
pub mod output;
pub mod request;
mod runtime;
mod service_client;

pub use app_client;
pub use app_config::APP;
pub use goodbase_client;
pub const NAME: &str = APP.bin_name;

use args::Args;
use commands::{Command, CommandContext, CommandOutput, Resource};
use output::Error;

/// Parse against the selected operation, including switches before the subcommand.
pub fn dispatch(resource: &Resource, argv: &[String]) -> Result<CommandOutput, Error> {
    dispatch_with_prefix(resource, argv, APP.api_prefix)
}

fn dispatch_with_prefix(
    resource: &Resource,
    argv: &[String],
    prefix: &str,
) -> Result<CommandOutput, Error> {
    let (operation, args) = Args::for_resource(argv, resource)?;
    let request = request::build_with_prefix(operation, &args, prefix)?;
    let client = client::Client::new(&args)?;
    if let Some(handler) = operation.handler {
        return handler(
            &CommandContext {
                operation,
                request,
                client,
            },
            &args,
        );
    }
    let body = client.execute(&request, &args)?;
    Ok(format::render(operation.view, &body, args.json())?.into_bytes())
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Exit {
    Success = 0,
    Failure = 1,
    Invalid = 2,
    Inconclusive = 3,
    Operational = 4,
}

pub fn run_cli(resources: impl Iterator<Item = impl Into<Command>>, prefix: &str) {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let resources: Vec<_> = resources.map(Into::into).collect();
    let exit = run(&args, &resources, prefix).unwrap_or_else(|error| {
        output::error(&error);
        Exit::Failure
    });
    if exit != Exit::Success {
        std::process::exit(exit as i32);
    }
}

fn run(argv: &[String], resources: &[Command], prefix: &str) -> Result<Exit, Error> {
    let help = |name| help::render(name, APP, resources);
    let Some(command) = argv.first().map(String::as_str) else {
        return Err(Error::Usage(help("").trim_end().into()));
    };
    let args = &argv[1..];
    let wants_help = args
        .iter()
        .take_while(|arg| *arg != "--")
        .any(|arg| matches!(arg.as_str(), "--help" | "-h"));
    match command {
        "help" | "--help" | "-h" => output::write(help(args.first().map_or("", String::as_str)))?,
        "--version" | "-v" => output::write(format!("{NAME} {}\n", env!("CARGO_PKG_VERSION")))?,
        _ if wants_help => output::write(help(command))?,
        "configure" => config::run(&Args::parse(args))?,
        "login" => oauth::login(&Args::with_flags(args, oauth::LOGIN_FLAGS))?,
        "logout" => oauth::logout(&Args::parse(args))?,
        "api" => {
            let args = Args::parse(args);
            args.validate(
                command,
                |flag| {
                    matches!(flag, "--account" | "--body" | "--query" | "--json")
                        || service_client::FLAGS.contains(&flag)
                },
                2,
            )?;
            let request = request::raw_with_prefix(&args, prefix)?;
            let body = client::execute(&request, &args)?;
            output::write(format::render(None, &body, true)?)?;
        }
        _ => match resources.iter().find(|r| r.name == command) {
            Some(Command::Http(resource)) => {
                output::write(dispatch_with_prefix(resource, args, prefix)?)?
            }
            Some(Command::LocalRuntime) => return Ok(runtime::run(args)),
            None => {
                return Err(
                    format!("Unknown command: {command}\n\n{}", help("").trim_end()).into(),
                );
            }
        },
    }
    Ok(Exit::Success)
}
