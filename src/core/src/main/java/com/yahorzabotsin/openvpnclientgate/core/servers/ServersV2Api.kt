package com.yahorzabotsin.openvpnclientgate.core.servers

import com.google.gson.annotations.SerializedName
import retrofit2.http.GET
import retrofit2.http.Headers
import retrofit2.http.Query

data class ServersPageResponse(
    @SerializedName("items") val items: List<ServerV2>?,
    @SerializedName("total") val total: Int = 0
)

/** Every call still asks the server; a stored answer is used only when the server answers 304. */
private const val REVALIDATE = "Cache-Control: max-age=0"

interface ServersV2Api {
    @Headers(REVALIDATE)
    @GET("api/v2/servers/countries/active")
    suspend fun getCountries(
        @Query("locale") locale: String
    ): List<CountryV2>

    @Headers(REVALIDATE)
    @GET("api/v2/servers")
    suspend fun getServers(
        @Query("locale") locale: String,
        @Query("countryCode") countryCode: String,
        @Query("isActive") isActive: Boolean = true,
        @Query("skip") skip: Int = 0,
        @Query("take") take: Int = 50
    ): ServersPageResponse
}
