using System.Runtime.CompilerServices;

// The regression-check runner exercises internals the same way the Swift checks reach into the core.
[assembly: InternalsVisibleTo("CrackCrew.Checks")]
[assembly: InternalsVisibleTo("CrackCrew.App")]
