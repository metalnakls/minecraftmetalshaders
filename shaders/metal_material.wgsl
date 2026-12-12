// Horizon builds its standard terrain vertex stage from this material contract.
fn material(input: MaterialInput) -> Surface {
    return Surface(input.albedo * input.tint * vec4(input.lightmap, 1.0));
}
