package com.harness;

import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.test.web.servlet.MockMvc;

import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.content;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * Security regression tests for CodeQL alert java/spring-boot-exposed-actuators-config.
 * Verifies that only the health endpoint is web-exposed, that sensitive endpoints
 * (env, beans, configprops, etc.) are not reachable, and that health details are hidden.
 */
@SpringBootTest
@AutoConfigureMockMvc
public class ActuatorSecurityTest {

    @Autowired
    private MockMvc mockMvc;

    @Test
    void healthEndpointIsExposed() throws Exception {
        mockMvc.perform(get("/actuator/health"))
                .andExpect(status().isOk());
    }

    @Test
    void sensitiveEndpointsAreNotExposed() throws Exception {
        String[] sensitivePaths = {
                "/actuator/env",
                "/actuator/info",
                "/actuator/beans",
                "/actuator/configprops",
                "/actuator/mappings",
                "/actuator/metrics",
                "/actuator/heapdump",
                "/actuator/threaddump",
                "/actuator/loggers",
                "/actuator/shutdown"
        };
        for (String path : sensitivePaths) {
            mockMvc.perform(get(path))
                    .andExpect(status().isNotFound())
                    .andExpect(content().string(
                            org.hamcrest.Matchers.not(org.hamcrest.Matchers.containsString("propertyNames"))));
        }
    }

    @Test
    void healthDetailsAreNotDisclosed() throws Exception {
        mockMvc.perform(get("/actuator/health"))
                .andExpect(status().isOk())
                .andExpect(content().string(
                        org.hamcrest.Matchers.not(org.hamcrest.Matchers.containsString("\"details\""))));
    }
}