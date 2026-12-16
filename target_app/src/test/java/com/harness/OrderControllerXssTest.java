package com.harness;

import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.http.MediaType;
import org.springframework.test.context.DirtiesContext;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders;

import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.*;

@SpringBootTest
@AutoConfigureMockMvc
@DirtiesContext(classMode = DirtiesContext.ClassMode.BEFORE_EACH_TEST_METHOD)
class OrderControllerXssTest {

    private static final String API_KEY = "secure-secret-key";

    @Autowired
    private MockMvc mockMvc;

    private static String payload() {
        return "<script>alert(1)</script>";
    }

    @Test
    @DisplayName("Valid bill returns structured JSON, not a raw string body")
    void billSuccessReturnsJson() throws Exception {
        mockMvc.perform(MockMvcRequestBuilders.post("/api/orders/bill/101")
                        .header("X-API-KEY", API_KEY)
                        .header("X-USER-ID", "user1"))
                .andExpect(status().isOk())
                .andExpect(content().contentTypeCompatibleWith(MediaType.APPLICATION_JSON))
                .andExpect(jsonPath("$.orderId").value("101"))
                .andExpect(jsonPath("$.status").value("BILLED"));
    }

    @Test
    @DisplayName("XSS payload in X-USER-ID header is rejected with 400")
    void xssInUserIdRejected() throws Exception {
        mockMvc.perform(MockMvcRequestBuilders.post("/api/orders/bill/101")
                        .header("X-API-KEY", API_KEY)
                        .header("X-USER-ID", payload()))
                .andExpect(status().isBadRequest())
                .andExpect(jsonPath("$.error").value("INVALID_USER_ID"))
                .andExpect(content().string(org.hamcrest.Matchers.not(org.hamcrest.Matchers.containsString("<script>"))));
    }

    @Test
    @DisplayName("XSS payload in order id path variable is rejected with 400")
    void xssInOrderIdRejected() throws Exception {
        mockMvc.perform(MockMvcRequestBuilders.post("/api/orders/bill/" + payload())
                        .header("X-API-KEY", API_KEY)
                        .header("X-USER-ID", "user1"))
                .andExpect(status().isBadRequest())
                .andExpect(jsonPath("$.error").value("INVALID_ORDER_ID"));
    }

    @Test
    @DisplayName("Ship endpoint enforces the same validation")
    void shipEndpointValidates() throws Exception {
        mockMvc.perform(MockMvcRequestBuilders.post("/api/orders/ship/101")
                        .header("X-API-KEY", API_KEY)
                        .header("X-USER-ID", payload()))
                .andExpect(status().isBadRequest())
                .andExpect(jsonPath("$.error").value("INVALID_USER_ID"));
    }

    @Test
    @DisplayName("Missing API key yields 401 JSON error")
    void missingApiKey() throws Exception {
        mockMvc.perform(MockMvcRequestBuilders.post("/api/orders/bill/101")
                        .header("X-USER-ID", "user1"))
                .andExpect(status().isUnauthorized())
                .andExpect(jsonPath("$.error").value("UNAUTHORIZED"));
    }
}