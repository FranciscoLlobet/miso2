pub const c = @cImport({
    @cDefine("_WINT_T", "1");
    @cDefine("wint_t", "unsigned int");
    //@cDefine("MQTT_CLIENT", "1");
    @cInclude("MQTTPacket.h");
});
