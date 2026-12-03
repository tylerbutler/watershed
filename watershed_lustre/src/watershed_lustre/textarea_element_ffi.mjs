// The single unsafe seam in `watershed_lustre/textarea_element`.
//
// A live `TextCrdt` handle crosses the custom-element property boundary as
// an opaque JavaScript value: typed out on the host side (`TextCrdt` posing
// as `Json` so `attribute.property` will carry it), and typed back in on the
// component side after the decoder has checked it has a handle's shape and
// wrapped it in `TextCrdtProperty`. The outbound direction is the identity at
// runtime. The inbound direction unwraps that checked wrapper. The coercion is
// entirely in the types, which is why it lives here and nowhere else.
export const identity = (value) => value;
export const textCrdtFromProperty = (property) => property.value;
