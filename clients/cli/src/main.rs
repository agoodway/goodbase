mod args;
mod client;
mod commands;
mod config;
mod format;
mod help;
mod output;
mod request;

use output::Error;

/// The CLI's name: the binary, the config file (`~/.<NAME>.json`) and the
/// prefix of its environment variables all come from the package name in
/// Cargo.toml.
pub const NAME: &str = env!("CARGO_PKG_NAME");

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if let Err(error) = run(&args) {
        output::error(&error);
        std::process::exit(1);
    }
}
fn run(argv: &[String]) -> Result<(), Error> {
    let Some(command) = argv.first().map(String::as_str) else {
        return Err(Error::Usage(help::text("").trim_end().into()));
    };
    if matches!(command, "help" | "--help" | "-h") {
        return output::write(help::text(argv.get(1).map_or("", String::as_str)));
    }
    if matches!(command, "--version" | "-v") {
        return output::write(format!("{NAME} {}\n", env!("CARGO_PKG_VERSION")));
    }
    // Anywhere on the line, up to a `--` that ends the options.
    let options = argv.iter().take_while(|arg| *arg != "--");
    if options
        .into_iter()
        .any(|arg| matches!(arg.as_str(), "--help" | "-h"))
    {
        return output::write(help::text(command));
    }
    let args = args::Args::parse(&argv[1..]);
    match command {
        "configure" => return config::run(&args),
        "api" => {
            args.validate(
                command,
                |flag| matches!(flag, "--body" | "--query" | "--json"),
                2,
            )?;
            let request = request::raw(&args)?;
            let body = client::execute(&request, &args)?;
            return output::write(format::render(None, &body, true)?);
        }
        _ => {}
    }
    let resource = commands::find(command).ok_or_else(|| {
        format!(
            "Unknown command: {command}\n\n{}",
            help::text("").trim_end()
        )
    })?;
    let name = args.positional(0).unwrap_or(resource.default);
    let operation = resource.operation(name).ok_or_else(|| {
        format!("Unknown {command} subcommand: {name}. Run '{NAME} help {command}' for usage.")
    })?;
    args.validate(
        command,
        |flag| operation.accepts(flag),
        1 + operation.id_count(),
    )?;
    let request = request::build(operation, &args)?;
    let body = client::execute(&request, &args)?;
    output::write(format::render(operation.view, &body, args.json())?)
}
