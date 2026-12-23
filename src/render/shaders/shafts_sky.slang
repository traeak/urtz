// Sun shafts: 1 where the sky is seen.  It is drawn as far away as can be, so
// that whatever is in front of the sky, leaves and fences too, hides it.
[shader("fragment")]
float4 fsMain() : SV_Target {
    return 1;
}
