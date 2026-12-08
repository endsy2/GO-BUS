# ─── Stage 1: Build ─────────────────────────────
# Same Gradle version as gradle-wrapper.properties. Using the preinstalled
# gradle instead of ./gradlew avoids downloading Gradle during every build.
FROM gradle:8.10.2-jdk17 AS build
WORKDIR /app

# Copy entire project
COPY . .

# Build the application
RUN gradle build -x test --no-daemon


# ─── Stage 2: Runtime ───────────────────────────
FROM eclipse-temurin:17-jre-jammy
WORKDIR /app

RUN apt-get update && apt-get install -y --no-install-recommends curl && rm -rf /var/lib/apt/lists/*

# Copy built jar with explicit name
COPY --from=build /app/build/libs/booking-service-1.0.0.jar app.jar

# Verify jar exists and list contents
RUN ls -lh /app/ && echo "Java version:" && java -version

EXPOSE 8083

# Add verbose logging to see what's happening
ENTRYPOINT ["sh", "-c", "echo 'Starting Booking Service on port '${PORT:-8083} && java -Dserver.port=${PORT:-8083} -Dspring.profiles.active=${SPRING_PROFILES_ACTIVE:-prod} -Xmx768m -Xms512m -jar app.jar"]
