#!perl

# We COULD make this a soft dependency and fall
# back to file(1) if that's available instead,
# but I doubt we have a second option on Windows.
requires 'File::LibMagic';

# I am not dealing with exe s**t on windows.
requires 'File::Which';
